# frozen_string_literal: true

# A forced stop of a polling worker mid-batch, against the in-process gateway:
# the jobs it fetched but never started go back to the engine by their
# timeout, and the kill says so, without a count.
RSpec.describe Busybee::Runner::Polling, "#kill!", :gateway do
  around { |example| isolate_busybee_hooks { example.run } }

  let(:started) { Queue.new }
  let(:worker_class) do
    started = self.started
    Class.new(Busybee::Worker) do
      job_type "polling_kill"
      worker_mode :polling
      define_method(:perform) do
        started << job.key
        sleep 0.5
        {}
      end
    end
  end
  let(:runner) do
    described_class.new(worker_class, runtime_config: Busybee::RuntimeConfig.new.resolve_for(worker_class),
                                      client: gateway.client)
  end

  before do
    jobs = [1, 2, 3].map { |key| FaultInjectionGateway.activated_job(type: "polling_kill", key: key) }
    gateway.on(:activate_jobs) { [Busybee::GRPC::ActivateJobsResponse.new(jobs: jobs)] }
    gateway.on(:complete_job) { Busybee::GRPC::CompleteJobResponse.new }
    gateway.on(:fail_job) { Busybee::GRPC::FailJobResponse.new }
  end

  it "hands back none of a batch's unstarted jobs mid-batch, and says it discards them" do
    log = capture_busybee_log do
      thread = Thread.new { runner.run! rescue nil } # rubocop:disable Style/RescueModifier
      started.pop
      runner.stop!(reason: :sigterm)
      runner.kill!
      thread.join(5)
    end

    aggregate_failures do
      expect(gateway.received(:fail_job)).to eq([])
      expect(log.grep(/Discarding|Handed back/)).
        to eq(["WARN [busybee] Discarding any unstarted jobs from the last fetch on kill! of (anonymous worker)"])
    end
  end
end
