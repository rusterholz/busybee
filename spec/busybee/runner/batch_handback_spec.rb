# frozen_string_literal: true

require "logger"
require "stringio"

# A stop arriving partway through a polled batch: every job after it goes back,
# and from the first handback to the batch's end, only hooks run the deadline.
# Each job comes in its own message, sent 0.2 s after the job before it went
# back; each "Activated" line for those takes 0.2 s to write, and their
# on_job_activated 0.15 s.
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
  around { |example| with_shutdown_wait_timeout(2000) { example.run } }

  before do
    handed_back = Queue.new
    gateway.on(:fail_job) do
      handed_back << :one
      Busybee::GRPC::FailJobResponse.new
    end
    gateway.on(:activate_jobs) do
      Enumerator.new do |messages|
        [1, 2, 3].each do |key|
          handed_back.pop && sleep(0.2) unless key == 1
          messages << Busybee::GRPC::ActivateJobsResponse.new(
            jobs: [FaultInjectionGateway.activated_job(type: "batch_handback", key: key)]
          )
        end
      end
    end
    Busybee.logger = Logger.new(StringIO.new).tap do |logger|
      logger.formatter = proc { |*, line| line.match?(/Activated batch_handback job #[23]/) ? sleep(0.2) && "" : "" }
    end
    Busybee.on_job_activated { |job| job.key == 1 ? runner.stop!(reason: :sigterm) : sleep(0.15) }
  end

  it "counts the hooks between the handbacks, not the engine's reads or busybee's own work" do
    run_to_completion

    remaining = runner.teardown_clock.remaining

    expect([gateway.received(:fail_job).map(&:jobKey), remaining]).to match([[1, 2, 3], be_within(0.1).of(1.7)])
  end
end
