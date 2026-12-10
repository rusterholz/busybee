# frozen_string_literal: true

# A forced stop of a worker mid-way through a batch it fetched by polling,
# against the in-process gateway: the jobs it never started go back to the
# engine by their timeout, and the kill says so, without a count. Hybrid, the
# default, polls its backlog the same way.
RSpec.describe "a forced stop mid-way through a polled batch", :gateway do # rubocop:disable RSpec/DescribeClass
  around { |example| isolate_busybee_hooks { example.run } }

  let(:started) { Queue.new }
  let(:release) { Concurrent::Event.new }

  after { release.set }

  before do
    jobs = [1, 2, 3].map { |key| FaultInjectionGateway.activated_job(type: "polling_kill", key: key) }
    gateway.on(:activate_jobs) { [Busybee::GRPC::ActivateJobsResponse.new(jobs: jobs)] }
    gateway.on(:complete_job) { Busybee::GRPC::CompleteJobResponse.new }
    gateway.on(:fail_job) { Busybee::GRPC::FailJobResponse.new }
    gateway.on(:stream_activated_jobs) { Enumerator.new { |_yielder| sleep 2 } }
  end

  def runner_for(mode)
    started = self.started
    held = release
    klass = Class.new(Busybee::Worker) do
      job_type "polling_kill"
      worker_mode mode
      define_method(:perform) do # the batch's first job, still in perform as the kill lands
        started << job.key
        held.wait(5)
        {}
      end
    end
    Busybee::Runner.for(klass, client: gateway.client)
  end

  %i[polling hybrid].each do |mode|
    it "hands back none of the batch's unstarted jobs on a #{mode} worker, and says it discards them" do
      runner = runner_for(mode)
      log = capture_busybee_log do
        thread = Thread.new { runner.run! rescue nil } # rubocop:disable Style/RescueModifier
        started.pop
        runner.stop!(reason: :sigterm)
        runner.kill!
        release.set
        thread.join(5)
      end

      aggregate_failures do
        expect(gateway.received(:fail_job)).to eq([])
        expect(log.grep(/Discarding|Handed back/)).
          to eq(["WARN [busybee] Discarding any unstarted jobs from the last fetch on kill! of (anonymous worker)"])
      end
    end
  end
end
