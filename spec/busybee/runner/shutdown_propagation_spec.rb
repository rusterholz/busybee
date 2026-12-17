# frozen_string_literal: true

# Busybee::Worker::Shutdown raised from a hook or by perform, run through a test
# worker (the base Runner's own activation, execution and teardown): wherever it
# starts, it reaches the runner and stops the worker after that one job.
RSpec.describe "a Shutdown on its way to the runner" do # rubocop:disable RSpec/DescribeClass
  let(:client) { build_test_client }

  around { |example| isolate_busybee_hooks { example.run } }

  def worker_class(shutdown_on: [], &perform)
    perform ||= proc { {} }
    Class.new(Busybee::Worker) do
      job_type "shutdown_propagation"
      shutdown_on(*shutdown_on) unless shutdown_on.empty?
      define_method(:perform, &perform)
    end
  end

  # Three jobs through one worker: the outcome, and whether perform ran past the first.
  def run_three(klass)
    jobs = (1..3).map { |key| build_test_job(type: "shutdown_propagation", key: key, client: client) }
    worker = start_test_worker(klass, client: client)
    raised = begin
      worker.activate(jobs)
      nil
    rescue Busybee::Worker::Shutdown => e
      e
    end
    worker.stop! unless worker.stopping?
    { raised: raised, reason: worker.stop_reason, jobs: jobs }
  end

  describe "from a call hook, past perform's own rescue" do
    it "isn't caught by a `rescue => e` around the client call" do
      Busybee.before_call(rpc: :publish_message) { raise Busybee::Worker::Shutdown, "replica lag too high" }
      performed = []
      klass = worker_class do
        performed << job.key
        client.publish_message("charged", correlation_key: "order-1")
        {}
      rescue => e # rubocop:disable Style/RescueStandardError, Lint/UselessAssignment
        {}
      end

      outcome = run_three(klass)

      expect([outcome[:raised].class, outcome[:reason], performed]).to eq([Busybee::Worker::Shutdown, :unhealthy, [1]])
    end
  end

  describe "unwinding past an after_perform that raises" do
    def performed_and_stopped(klass)
      performed = []
      klass.prepend(Module.new { define_method(:perform) { (performed << job.key) && super() } })
      outcome = nil
      log = capture_busybee_log { outcome = run_three(klass) }
      [outcome, performed, log]
    end

    it "still stops the worker on a shutdown_on match, logging the after_perform error" do
      Busybee.after_perform { raise "metrics backend down" }
      outcome, performed, log = performed_and_stopped(worker_class(shutdown_on: [IOError]) { raise IOError, "db gone" })

      aggregate_failures do
        expect([outcome[:reason], performed]).to eq([:unhealthy, [1]])
        expect(outcome[:raised].cause).to be_a(IOError)
        expect(log.grep(/Ignoring error raised by a hook.*RuntimeError: metrics backend down/).size).to eq(1)
      end
    end

    it "still stops the worker on perform's own Shutdown" do
      Busybee.after_perform { raise "metrics backend down" }
      klass = worker_class { raise Busybee::Worker::Shutdown, "replica lag too high" }
      outcome, performed, = performed_and_stopped(klass)

      expect([outcome[:reason], outcome[:raised]&.message, performed]).to eq([:unhealthy, "replica lag too high", [1]])
    end

    it "keeps the Shutdown already unwinding over one after_perform raises" do
      Busybee.after_perform { raise Busybee::Worker::Shutdown, "after_perform's" }
      outcome, performed, = performed_and_stopped(worker_class { raise Busybee::Worker::Shutdown, "perform's" })

      expect([outcome[:raised]&.message, performed]).to eq(["perform's", [1]])
    end

    it "reads only this job's Shutdown as unwinding, not one an enclosing rescue is handling" do
      Busybee.after_perform { raise IOError, "db gone" }
      outcome = begin
        raise Busybee::Worker::Shutdown, "handled by the caller"
      rescue Busybee::Worker::Shutdown
        run_three(worker_class(shutdown_on: [IOError]))
      end

      expect([outcome[:raised]&.cause.class, outcome[:jobs].map(&:status)]).to eq([IOError, %i[complete ready ready]])
    end
  end

  describe "where an ordinary error would fail the job" do
    shared_examples "a failed job that stops the worker" do |message|
      it "fails that job, spending a retry, and stops the worker" do
        outcome = run_three(klass)
        first = outcome[:jobs].first

        aggregate_failures do
          expect(outcome[:reason]).to eq(:unhealthy)
          expect([first.status, first.error&.message]).to eq([:failed, message])
          expect(client.received(:fail_job).first).to have_attributes(jobKey: 1, retries: 2)
        end
      end
    end

    context "when a perform hook raises it" do
      let(:klass) { worker_class }

      before { Busybee.before_perform { raise Busybee::Worker::Shutdown, "replica lag too high" } }

      it_behaves_like "a failed job that stops the worker", "replica lag too high"
    end

    context "when perform raises it" do
      let(:klass) { worker_class { raise Busybee::Worker::Shutdown, "replica lag too high" } }

      it_behaves_like "a failed job that stops the worker", "replica lag too high"
    end

    context "when perform raises an error listed in shutdown_on" do
      let(:klass) { worker_class(shutdown_on: [IOError]) { raise IOError, "db gone" } }

      it_behaves_like "a failed job that stops the worker", "db gone"
    end

    context "when a listed error arrives wrapped, as a database adapter raises it" do
      let(:connection_failed) { stub_const("ConnectionFailed", Class.new(StandardError)) }
      let(:wrapped_db_gone) do
        wrapper = connection_failed
        proc do
          raise IOError, "db gone"
        rescue IOError
          raise wrapper, "IOError: db gone"
        end
      end

      context "when perform raises it" do
        let(:klass) { worker_class(shutdown_on: [IOError], &wrapped_db_gone) }

        it_behaves_like "a failed job that stops the worker", "IOError: db gone"

        it "records the wrapper, not the listed error, on the job" do
          expect(run_three(klass)[:jobs].first.error).to be_a(connection_failed)
        end
      end

      context "when a perform hook raises it" do
        let(:klass) { worker_class(shutdown_on: [IOError]) }

        before do
          raising = wrapped_db_gone
          Busybee.around_perform { raising.call }
        end

        it_behaves_like "a failed job that stops the worker", "IOError: db gone"
      end
    end
  end

  describe "past an on_job_executed that raises" do
    it "keeps the shutdown_on match as the stop's error, logging the hook's own" do
      errors = []
      Busybee.on_job_executed { raise "metrics backend down" }
      Busybee.on_worker_shutdown { |status| errors << status.error }
      klass = worker_class(shutdown_on: [IOError]) { raise IOError, "db gone" }
      outcome = nil
      log = capture_busybee_log { outcome = run_three(klass) }

      aggregate_failures do
        expect([outcome[:reason], outcome[:raised]&.cause]).to match([:unhealthy, an_instance_of(IOError)])
        expect(errors).to match([an_instance_of(IOError)])
        expect(log.grep(/Ignoring error raised by a hook.*RuntimeError: metrics backend down/).size).to eq(1)
      end
    end
  end

  describe "during automatic completion" do
    it "stops the worker on a call hook's Shutdown, leaving the job unresolved with the Shutdown as its error" do
      Busybee.before_call(rpc: :complete_job) { raise Busybee::Worker::Shutdown, "replica lag too high" }

      outcome = run_three(worker_class)
      first = outcome[:jobs].first

      aggregate_failures do
        expect([outcome[:reason], first.status, first.error&.message]).
          to eq([:unhealthy, :ready, "replica lag too high"])
        expect(client.received(:complete_job)).to be_empty
        expect(client.received(:fail_job).map(&:jobKey)).to eq([2, 3])
      end
    end

    it "stops the worker on around_call's Shutdown" do
      Busybee.around_call(rpc: :complete_job) { |_call, proceed| proceed.call && raise(Busybee::Worker::Shutdown) }

      expect(run_three(worker_class)[:reason]).to eq(:unhealthy)
    end

    it "stops the worker on a call hook's error listed in Busybee.shutdown_on_errors" do
      with_shutdown_on_errors(IOError) do
        Busybee.before_call(rpc: :complete_job) { raise IOError, "replica gone" }

        expect(run_three(worker_class)[:reason]).to eq(:unhealthy)
      end
    end

    it "stops the worker when the engine's refusal matches the worker's shutdown_on" do
      client.on(:complete_job) { raise GRPC::Internal, "storage unavailable" }
      outcome = run_three(worker_class(shutdown_on: [Busybee::Error]))

      expect([outcome[:reason], outcome[:raised]&.cause]).to match([:unhealthy, an_instance_of(Busybee::GRPC::Error)])
    end

    it "stops the worker when the engine's refusal matches Busybee.shutdown_on_errors" do
      client.on(:complete_job) { raise GRPC::Internal, "storage unavailable" }

      with_shutdown_on_errors(Busybee::Error) { expect(run_three(worker_class)[:reason]).to eq(:unhealthy) }
    end
  end

  describe "during automatic failure" do
    let(:failing) { worker_class { raise "perform broke" } }

    it "stops the worker on a call hook's Shutdown, leaving the job unresolved with perform's error" do
      Busybee.before_call(rpc: :fail_job) { |call| raise Busybee::Worker::Shutdown if call.request.jobKey == 1 }
      outcome = run_three(failing)
      first = outcome[:jobs].first

      expect([outcome[:reason], first.status, first.error&.message]).to eq([:unhealthy, :ready, "perform broke"])
    end

    it "stops the worker when the engine's refusal matches the worker's shutdown_on" do
      client.on(:fail_job) do |request|
        raise GRPC::Internal, "storage unavailable" if request.jobKey == 1

        Busybee::GRPC::FailJobResponse.new
      end

      expect(run_three(worker_class(shutdown_on: [Busybee::Error]) { raise "perform broke" })[:reason]).
        to eq(:unhealthy)
    end

    # What fail! raises must not take perform's error, still in flight, as its cause.
    context "when perform's error is listed and failing the job fails too" do
      shared_examples "a stop on perform's error" do
        it "stops the worker on perform's error, logging the failed fail" do
          errors = []
          Busybee.on_worker_shutdown { |status| errors << status.error }
          klass = worker_class(shutdown_on: [IOError]) { raise IOError, "db gone" }
          outcome = nil
          log = capture_busybee_log { outcome = run_three(klass) }

          aggregate_failures do
            expect([outcome[:reason], outcome[:raised]&.cause]).to match([:unhealthy, an_instance_of(IOError)])
            expect(errors).to match([an_instance_of(IOError)])
            expect(log.grep(/Failed to fail shutdown_propagation job #1, left to time out/).size).to eq(1)
          end
        end
      end

      context "with the engine refusing the call" do
        before { client.on(:fail_job) { raise GRPC::Unavailable, "gateway gone" } }

        it_behaves_like "a stop on perform's error"
      end

      context "with before_call raising on it" do
        before { Busybee.before_call(rpc: :fail_job) { raise "call hook broke" } }

        it_behaves_like "a stop on perform's error"
      end
    end
  end

  describe "from before_call on a call perform makes" do
    it "stops the worker on an error listed only in the worker's shutdown_on" do
      Busybee.before_call(rpc: :publish_message) { raise IOError, "replica gone" }
      klass = worker_class(shutdown_on: [IOError]) do
        client.publish_message("charged", correlation_key: "order-1")
        {}
      end

      expect(run_three(klass)[:reason]).to eq(:unhealthy)
    end
  end

  def with_shutdown_on_errors(*classes)
    saved = Busybee.instance_variable_get(:@shutdown_on_errors)
    Busybee.shutdown_on_errors = classes
    yield
  ensure
    Busybee.instance_variable_set(:@shutdown_on_errors, saved)
  end
end
