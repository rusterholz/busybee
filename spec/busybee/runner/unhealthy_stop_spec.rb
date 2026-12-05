# frozen_string_literal: true

require "concurrent"

# A worker declaring itself unhealthy, with a real client, on each runner and
# thread a Busybee::Worker::Shutdown can start from. However it arrives, it
# stops the worker gracefully: the fire alarm stays quiet, the jobs it never
# started go back, and the Shutdown is what the run ends on.
RSpec.describe "an unhealthy worker's stop", :gateway do # rubocop:disable RSpec/DescribeClass
  let(:stream_gate) { Queue.new }
  let(:runtime_config) { Busybee::RuntimeConfig.new.resolve_for(worker_class) }

  around { |example| isolate_busybee_hooks { example.run } }

  before do
    gateway.on(:complete_job) { Busybee::GRPC::CompleteJobResponse.new }
    gateway.on(:fail_job) { Busybee::GRPC::FailJobResponse.new }
  end

  after { stream_gate.close }

  def worker(mode, type: "unhealthy_stop", &perform)
    perform ||= proc { raise Busybee::Worker::Shutdown, "replica lag too high" }
    Class.new(Busybee::Worker) do
      job_type type
      worker_mode mode
      define_method(:perform, &perform)
    end
  end

  def wire_job(key, type: "unhealthy_stop") = FaultInjectionGateway.activated_job(type: type, key: key)

  def stream(*keys)
    gate = stream_gate
    jobs = keys.map { |key| wire_job(key) }
    gateway.on(:stream_activated_jobs) do
      Enumerator.new do |yielder|
        jobs.each { |job| yielder << job }
        gate.pop
      rescue ClosedQueueError
        nil
      end
    end
  end

  def poll(*keys)
    batches = Queue.new.tap { |queue| queue << keys.map { |key| wire_job(key) } }
    gateway.on(:activate_jobs) do
      jobs = batches.empty? ? [] : batches.pop
      sleep 0.02 if jobs.empty?
      [Busybee::GRPC::ActivateJobsResponse.new(jobs: jobs)]
    end
  end

  shared_examples "a graceful unhealthy stop" do |handed_back:|
    it "ends the run on the Shutdown, the fire alarm quiet, as reason :unhealthy" do
      raised = :unset
      status = shutdown_status_from { raised = run_to_completion }

      aggregate_failures do
        expect(raised).to be_a(Busybee::Worker::Shutdown)
        expect(Busybee::Runner.exit_immediately?).to be(false)
        expect(status&.reason).to eq(:unhealthy)
      end
    end

    it "hands back every job it never started" do
      run_to_completion

      expect(gateway.received(:fail_job).map(&:jobKey)).to include(*handed_back)
    end
  end

  context "when perform raises it on a polling worker" do
    let(:worker_class) { worker(:polling) }
    let(:runner) { Busybee::Runner::Polling.new(worker_class, runtime_config: runtime_config, client: gateway.client) }

    before { poll(1, 2) }

    it_behaves_like "a graceful unhealthy stop", handed_back: [2]
  end

  context "when perform raises it on a buffered streaming worker" do
    let(:worker_class) { worker(:streaming) }
    let(:runner) { Busybee::Runner::Streaming.new(worker_class, runtime_config: runtime_config, client: gateway.client) }

    before do
      gate = Queue.new
      Busybee.on_job_activated { |job| gate << job.key }
      Busybee.before_perform { 2.times { gate.pop } } # job 2 is buffered before perform raises
      stream(1, 2)
    end

    it_behaves_like "a graceful unhealthy stop", handed_back: [2]
  end

  context "when perform raises it on a hybrid worker draining its backlog" do
    let(:worker_class) { worker(:hybrid) }
    let(:runner) { Busybee::Runner::Hybrid.new(worker_class, runtime_config: runtime_config, client: gateway.client) }

    before do
      stream
      poll(1, 2)
    end

    it_behaves_like "a graceful unhealthy stop", handed_back: [2]
  end

  context "when on_job_activated raises it on a streaming worker's stream reader" do
    let(:worker_class) { worker(:streaming) { {} } }
    let(:runner) { Busybee::Runner::Streaming.new(worker_class, runtime_config: runtime_config, client: gateway.client) }

    before do
      Busybee.on_job_activated { raise Busybee::Worker::Shutdown, "replica lag too high" }
      stream(1)
    end

    it_behaves_like "a graceful unhealthy stop", handed_back: [1]
  end

  context "when a call hook raises it as a job goes back during the stop" do
    let(:worker_class) { worker(:polling) }
    let(:runner) { Busybee::Runner::Polling.new(worker_class, runtime_config: runtime_config, client: gateway.client) }

    before { poll(1, 2) }

    it "still closes the job it was handing back, and finishes the stop" do
      closed = Concurrent::Array.new
      Busybee.on_job_not_executed { |job| closed << job.key }
      Busybee.before_call(rpc: :fail_job) do |call|
        raise Busybee::Worker::Shutdown if call.request.errorMessage.start_with?("Worker") # handbacks only
      end
      raised = run_to_completion

      aggregate_failures do
        expect(raised).to be_a(Busybee::Worker::Shutdown)
        expect(closed).to eq([2])
        expect(Busybee::Runner.exit_immediately?).to be(false)
      end
    end
  end

  context "when one worker of a multi-worker process declares itself unhealthy" do
    let(:worker_class) { worker(:streaming) }
    let(:sibling_class) { worker(:polling, type: "unhealthy_sibling") { {} } }
    let(:runner) { Busybee::Runner::Multi.new([worker_class, sibling_class], client: gateway.client) }

    before do
      gate = Queue.new
      Busybee.on_job_activated { |job| gate << job.key if job.type == "unhealthy_stop" }
      Busybee.before_perform { 2.times { gate.pop } }
      stream(1, 2)
      gateway.on(:activate_jobs) do
        sleep 0.02
        [Busybee::GRPC::ActivateJobsResponse.new(jobs: [])]
      end
    end

    it "stops the rest gracefully under :unhealthy, handing back rather than discarding" do
      raised = :unset
      statuses = shutdown_statuses_from { raised = run_to_completion }

      aggregate_failures do
        expect(raised).to be_a(Busybee::Worker::Shutdown)
        expect(Busybee::Runner.exit_immediately?).to be(false)
        expect(statuses.map(&:reason)).to eq(%i[unhealthy unhealthy])
        expect(gateway.received(:fail_job).map(&:jobKey)).to include(2)
      end
    end
  end

  context "when a test worker's perform raises it" do
    it "raises it out of execute_worker after handing back the rest, the fire alarm quiet" do
      client = build_test_client
      jobs = [1, 2].map { |key| build_test_job(type: "unhealthy_stop", key: key, client: client) }

      expect { execute_worker(worker(:polling), jobs: jobs) }.to raise_error(Busybee::Worker::Shutdown)
      expect([Busybee::Runner.exit_immediately?, client.received(:fail_job).map(&:jobKey)]).to eq([false, [1, 2]])
    end
  end
end
