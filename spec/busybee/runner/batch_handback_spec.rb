# frozen_string_literal: true

require "logger"
require "stringio"

# A stop arriving partway through a polled batch: every job after it goes back,
# and from the first handback to the batch's end, only hooks run the deadline.
# Each job comes in its own message, read 2 s after the job before it went back;
# each "Activated" line for those takes 2 s to write, and their on_job_activated
# 1 s, on the runner's teardown clock (a SteppedClock).
RSpec.describe "a polled batch handing jobs back", :gateway do # rubocop:disable RSpec/DescribeClass
  let(:worker_class) do
    Class.new(Busybee::Worker) do
      job_type "batch_handback"
      worker_mode :polling

      def perform = {}
    end
  end

  let(:runtime_config) { Busybee::RuntimeConfig.new.resolve_for(worker_class) }
  let(:runner) { Busybee::Runner::Polling.new(worker_class, runtime_config: runtime_config, client: gateway.client) }

  around { |example| isolate_busybee_hooks { example.run } }
  around { |example| with_shutdown_wait_timeout(20_000) { example.run } }

  before do
    time = SteppedClock.new
    allow(Busybee::Runner::TeardownClock).to(receive(:new).and_wrap_original { |original| original.call(now: time) })
    handed_back = Queue.new
    gateway.on(:fail_job) do
      handed_back << :one
      Busybee::GRPC::FailJobResponse.new
    end
    gateway.on(:activate_jobs) do
      Enumerator.new do |messages|
        [1, 2, 3].each do |key|
          handed_back.pop && time.advance(2) unless key == 1
          messages << Busybee::GRPC::ActivateJobsResponse.new(
            jobs: [FaultInjectionGateway.activated_job(type: "batch_handback", key: key)]
          )
        end
      end
    end
    slow = /Activated batch_handback job #[23]/
    Busybee.logger = Logger.new(StringIO.new).tap do |logger|
      logger.formatter = proc { |*, line| "".tap { time.advance(2) if line.match?(slow) } }
    end
    Busybee.on_job_activated { |job| job.key == 1 ? runner.stop!(reason: :sigterm) : time.advance(1) }
  end

  it "counts the hooks between the handbacks, not the engine's reads or busybee's own work" do
    run_to_completion

    expect([gateway.received(:fail_job).map(&:jobKey), runner.teardown_clock.remaining]).to eq([[1, 2, 3], 18])
  end
end
