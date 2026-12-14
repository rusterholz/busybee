# frozen_string_literal: true

require "concurrent"

# A streaming worker whose pump is still inside job 2's on_job_activated when
# the teardown stops waiting for it. Job 1's perform stops the worker once job 2's
# hook has begun; that hook holds until the run has returned.
RSpec.describe "a pump job held past the drain's wait", :gateway do # rubocop:disable RSpec/DescribeClass
  let(:hook_began) { Concurrent::Event.new }
  let(:release) { Concurrent::Event.new }
  let(:hook_done) { Concurrent::Event.new }
  let(:not_executed) { Concurrent::Array.new }

  let(:worker_class) do
    began = hook_began
    stop = -> { runner.stop! }
    Class.new(Busybee::Worker) do
      job_type "pump_join_timeout"
      worker_mode :streaming

      define_method(:perform) do
        began.wait(5) # a stop before the pump reads job 2 would leave it on the wire
        stop.call
      end
    end
  end

  let(:runtime_config) { Busybee::RuntimeConfig.new.resolve_for(worker_class) }
  let(:runner) { Busybee::Runner::Streaming.new(worker_class, runtime_config: runtime_config, client: gateway.client) }
  let(:stream_jobs) { Queue.new }

  around { |example| isolate_busybee_hooks { with_shutdown_wait_timeout(300) { example.run } } }

  before do
    gateway.on(:complete_job) { Busybee::GRPC::CompleteJobResponse.new }
    gateway.on(:fail_job) { Busybee::GRPC::FailJobResponse.new }
    jobs = stream_jobs
    gateway.on(:stream_activated_jobs) do
      Enumerator.new { |yielder| while (job = jobs.pop) do yielder << job end }
    end
    closed = not_executed
    Busybee.on_job_not_executed { |job| closed << job.key }
    [1, 2].each { |key| stream_jobs << FaultInjectionGateway.activated_job(type: "pump_join_timeout", key: key) }
  end

  after do
    release.set
    stream_jobs.close
  end

  def hold_activation(&after_release)
    began = hook_began
    held = release
    done = hook_done
    Busybee.on_job_activated do |job|
      next unless job.key == 2

      began.set
      held.wait(5)
      done.set
      after_release&.call
    end
  end

  # Runs the worker to its end, then lets job 2's hook return and gives the pump
  # a moment to do whatever it would with the job.
  def run_then_release
    run_to_completion(seconds: 5)
    handed_back = gateway.received(:fail_job).map(&:jobKey)
    release.set
    hook_done.wait(5)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.3
    sleep 0.01 until gateway.received(:fail_job).size > 1 || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    handed_back
  end

  it "hands the job back from the teardown, once" do
    hold_activation

    handed_back = run_then_release

    aggregate_failures do
      expect(handed_back).to eq([2])
      expect(gateway.received(:fail_job).map(&:jobKey)).to eq([2])
      expect(not_executed).to eq([2])
    end
  end

  it "hands it back once when its hook then declares the worker down" do
    hold_activation { raise Busybee::Worker::Shutdown, "replica lag too high" }

    run_then_release

    aggregate_failures do
      expect(gateway.received(:fail_job).map(&:jobKey)).to eq([2])
      expect(not_executed).to eq([2])
    end
  end
end
