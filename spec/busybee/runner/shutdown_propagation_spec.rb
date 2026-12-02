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
  end

  describe "raised outright by a perform hook" do
    it "fails that job, spending a retry, and stops the worker" do
      Busybee.before_perform { raise Busybee::Worker::Shutdown, "replica lag too high" }

      outcome = run_three(worker_class)
      first = outcome[:jobs].first

      aggregate_failures do
        expect(outcome[:reason]).to eq(:unhealthy)
        expect([first.status, first.error&.message]).to eq([:failed, "replica lag too high"])
        expect(client.received(:fail_job).first).to have_attributes(jobKey: 1, retries: 2)
      end
    end
  end
end
