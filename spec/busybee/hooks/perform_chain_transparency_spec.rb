# frozen_string_literal: true

require "busybee/testing"

RSpec.describe "the around_perform chain, seen from where it is entered" do # rubocop:disable RSpec/DescribeClass
  let(:not_found) { stub_const("CustomerNotFound", Class.new(StandardError)) }
  let(:client) { build_test_client }
  let(:job) { build_test_job(type: worker.job_type, client: client) }
  let(:seen) { [] } # what each observing middleware's perform.call raised, outermost last

  let(:worker) do
    error_class = not_found
    stub_const("LookupCustomerWorker", Class.new(Busybee::Worker) do
      job_type "lookup_customer"
      output :found
      define_method(:perform) { raise error_class, "no customer 42" }
    end)
  end

  around { |example| isolate_busybee_hooks { example.run } }

  # Registered first, so outermost: records what its perform.call raised, then lets it go.
  def observe_from_outside
    trail = seen
    Busybee.around_perform do |_job, perform|
      perform.call
    rescue Exception => e # rubocop:disable Lint/RescueException
      trail << e
      raise
    end
  end

  def swallow(&after)
    error_class = not_found
    Busybee.around_perform do |j, perform|
      perform.call
    rescue error_class => e
      after&.call(j, e)
    end
  end

  def run_job = execute_worker(worker, job: job)
  def fail_messages = client.received(:fail_job).map(&:errorMessage)

  def run_raising(error_class)
    raised = nil
    begin
      run_job
    rescue error_class => e
      raised = e
    end
    raised
  end

  describe "a middleware that rescues perform's error and returns" do
    it "fails the job with perform's error, instead of completing it" do
      swallow
      run_job

      expect(client.received(:complete_job)).to be_empty
      expect(fail_messages).to contain_exactly(/CustomerNotFound.*no customer 42/)
      expect([job.status, job.error]).to match([:failed, an_instance_of(not_found)])
    end

    it "hands an outer middleware perform's error, at every depth" do
      observe_from_outside
      swallow
      swallow
      run_job

      expect(seen).to contain_exactly(an_instance_of(not_found))
      expect(fail_messages).to contain_exactly(/CustomerNotFound/)
    end
  end

  describe "a middleware that rescues perform's error and resolves the job" do
    it "completes it, with both its variables and perform's error on the job" do
      swallow { |j, _e| j.complete!(found: false) }
      lines = capture_busybee_log { run_job }

      expect([job.status, job.result, job.error]).to match([:complete, { "found" => false }, an_instance_of(not_found)])
      expect(fail_messages).to be_empty
      expect(lines.grep(/Ignoring error from/)).to contain_exactly(
        /\AINFO \[busybee\] Ignoring error from lookup_customer job #\d+, already complete, at .+ \(CustomerNotFound: no customer 42\)\z/ # rubocop:disable Layout/LineLength
      )
    end

    it "still stops the worker when perform's error is one it shuts down on" do
      worker.shutdown_on(not_found)
      swallow { |j, _e| j.complete!(found: false) }

      raised = run_raising(Busybee::Worker::Shutdown)
      expect(raised.cause).to be_an_instance_of(not_found)
      expect(job.status).to eq(:complete)
    end

    it "throws the middleware's BPMN error, keeping its code on the job" do
      swallow { |j, e| j.throw_bpmn_error!("CUSTOMER_NOT_FOUND", e.message) }
      run_job

      expect(client.received(:throw_error).map(&:errorCode)).to eq(["CUSTOMER_NOT_FOUND"])
      expect([job.status, job.error_code]).to eq([:error, "CUSTOMER_NOT_FOUND"])
      expect(fail_messages).to be_empty
    end
  end

  describe "a middleware that rescues perform's error and raises its own" do
    it "logs an ordinary error of its own and raises perform's" do
      observe_from_outside
      swallow { |_j, _e| raise ArgumentError, "reporter down" }
      lines = capture_busybee_log { run_job }

      expect(seen).to contain_exactly(an_instance_of(not_found))
      expect(fail_messages).to contain_exactly(/CustomerNotFound/)
      expect(lines.grep(/Ignoring error raised by a hook/)).to contain_exactly(/\(ArgumentError: reporter down\)\z/)
    end

    it "stops the worker on its own error the worker shuts down on, after failing the job with perform's" do
      breaker_open = stub_const("BreakerOpen", Class.new(StandardError))
      worker.shutdown_on(breaker_open)
      observe_from_outside
      swallow { |_j, _e| raise breaker_open, "too many failures" }

      raised = run_raising(Busybee::Worker::Shutdown)
      expect(raised.cause).to be_an_instance_of(breaker_open)
      expect(seen).to contain_exactly(an_instance_of(not_found))
      expect(fail_messages).to contain_exactly(/CustomerNotFound/)
      expect(job.error).to be_an_instance_of(not_found)
    end

    context "when it raises Shutdown after its rescue has ended" do
      let(:shutdown) { Busybee::Worker::Shutdown.new("breaker open") }

      # A breaker counting failures across jobs: its Shutdown carries no cause.
      def trip_breaker(shutdown)
        error_class = not_found
        Busybee.around_perform do |_job, perform|
          failed = false
          begin
            perform.call
          rescue error_class
            failed = true
          end
          raise shutdown if failed
        end
      end

      it "fails the job with perform's error, and then stops the worker on that Shutdown" do
        observe_from_outside
        trip_breaker(shutdown)

        expect(run_raising(Busybee::Worker::Shutdown)).to be(shutdown)
        expect(seen).to contain_exactly(an_instance_of(not_found))
        expect(fail_messages).to contain_exactly(/CustomerNotFound.*no customer 42/)
        expect(job.error).to be_an_instance_of(not_found)
      end

      it "stops once when two middlewares each raise one, on the first raised" do
        observe_from_outside
        trip_breaker(Busybee::Worker::Shutdown.new("outer breaker"))
        trip_breaker(shutdown)

        expect(run_raising(Busybee::Worker::Shutdown)).to be(shutdown)
        expect(seen).to contain_exactly(an_instance_of(not_found))
        expect(fail_messages.size).to eq(1)
      end

      it "logs an error from after_perform rather than letting it replace the stop" do
        trip_breaker(shutdown)
        Busybee.after_perform { raise "after boom" }
        lines = capture_busybee_log { expect(run_raising(Busybee::Worker::Shutdown)).to be(shutdown) }

        expect(lines.grep(/Ignoring error raised by a hook/)).to contain_exactly(/\(RuntimeError: after boom\)\z/)
        expect(job.error).to be_an_instance_of(not_found)
      end
    end

    it "lets an error that pulls the fire alarm unwind as itself, through every outer middleware" do
      alarm = NotImplementedError.new("out of luck")
      observe_from_outside
      swallow
      swallow { |_j, _e| raise alarm }

      expect(run_raising(NotImplementedError)).to be(alarm)
      expect(seen).to contain_exactly(alarm)
      expect(fail_messages).to be_empty
      expect(job.error).to be_an_instance_of(not_found)
    end
  end

  describe "a middleware rescuing Exception around a perform that raises Shutdown" do
    let(:worker) do
      stub_const("StoppingWorker", Class.new(Busybee::Worker) do
        job_type "stopping"
        define_method(:perform) { raise Busybee::Worker::Shutdown, "replica lag" }
      end)
    end

    it "can't swallow the stop" do
      observe_from_outside
      Busybee.around_perform do |_job, perform|
        perform.call
      rescue Exception # rubocop:disable Lint/RescueException
        nil
      end

      raised = run_raising(Busybee::Worker::Shutdown)
      expect(raised.message).to start_with("replica lag")
      expect(seen).to contain_exactly(be(raised))
    end
  end
end
