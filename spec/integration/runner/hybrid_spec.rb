# frozen_string_literal: true

require "concurrent"
require "json"
require "securerandom"

RSpec.describe Busybee::Runner::Hybrid, :integration do
  subject(:runner) { described_class.new(worker_class, runtime_config: runtime_config, client: client) }

  let(:job_bpmn_path) { File.expand_path("../../fixtures/job_process.bpmn", __dir__) }
  let(:client) { local_busybee_client }
  let(:runtime_config) { Busybee::RuntimeConfig.new.resolve_for(worker_class) }
  let(:performed_job_keys) { Concurrent::Array.new }

  # max_jobs: 3 forces multiple poll cycles during drain — 10 jobs = 4 polls (3+3+3+1).
  let(:worker_class) do
    keys = performed_job_keys
    Class.new(Busybee::Worker) do
      job_type "process-order"
      polling max_jobs: 3

      define_method(:perform) do
        keys << job.key
      end
    end
  end

  around do |example|
    original = Busybee.credential_type
    Busybee.credential_type = :insecure
    example.run
    Busybee.credential_type = original
  end

  before do
    client.deploy_process(job_bpmn_path)
  end

  context "with heavy backlog and no stream work" do
    it "drains all pre-existing jobs across multiple poll cycles" do
      # 10 jobs with max_jobs: 3 → 4 poll cycles (3+3+3+1), plus caught-up detection (1 < 3)
      instance_keys = 10.times.map { create_job_instance }

      begin
        runner_thread = Thread.new { runner.run! }

        wait_until(timeout: 15) { performed_job_keys.length >= 10 }

        runner.stop!
        runner_thread.join(5)

        expect(performed_job_keys.length).to eq(10)
        expect(performed_job_keys.uniq.length).to eq(10)
        expect(runner.running?).to be false
      ensure
        instance_keys.each { |key| cancel_instance(key) }
      end
    end
  end

  context "with heavy stream work and no backlog" do
    it "processes all jobs arriving via stream after empty drain" do
      runner_thread = Thread.new { runner.run! }
      sleep 0.5 # allow stream to register and drain to complete (no backlog → immediate)

      instance_keys = []
      begin
        8.times { instance_keys << create_job_instance }

        wait_until(timeout: 15) { performed_job_keys.length >= 8 }

        runner.stop!
        runner_thread.join(5)

        expect(performed_job_keys.length).to eq(8)
        expect(performed_job_keys.uniq.length).to eq(8)
      ensure
        instance_keys.each { |key| cancel_instance(key) }
      end
    end
  end

  context "with heavy backlog and stream work" do
    it "drains backlog via polling then transitions to processing stream jobs" do
      # 7 backlog jobs = 3 poll cycles (3+3+1)
      instance_keys = 7.times.map { create_job_instance }

      begin
        runner_thread = Thread.new { runner.run! }

        # Wait for backlog to drain
        wait_until(timeout: 15) { performed_job_keys.length >= 7 }

        # Now create more jobs — these can only arrive via stream (backlog is drained,
        # and the gateway routes new jobs to the open stream, not to polls)
        5.times { instance_keys << create_job_instance }

        wait_until(timeout: 15) { performed_job_keys.length >= 12 }

        runner.stop!
        runner_thread.join(5)

        expect(performed_job_keys.length).to eq(12)
        expect(performed_job_keys.uniq.length).to eq(12)
      ensure
        instance_keys.each { |key| cancel_instance(key) }
      end
    end
  end

  # Since camunda#46641, a job whose activation lapses, or that the engine
  # yields, goes only to pollers. A one-second backoff cap (and lease, where it
  # lapses) keeps each example to a few seconds.
  context "with a job the engine hands only to pollers" do
    let(:typed_bpmn_path) { File.expand_path("../../fixtures/typed_job_process.bpmn", __dir__) }
    let(:lapsing_type) { "lapsing-#{SecureRandom.hex(4)}" }
    let(:activated_keys) { Concurrent::Array.new }
    let(:lapsing_runner) do
      described_class.new(lapsing_worker, runtime_config: Busybee::RuntimeConfig.new.resolve_for(lapsing_worker),
                                          client: client)
    end

    def lapsing_worker_class(&perform)
      type = lapsing_type
      Class.new(Busybee::Worker) do
        job_type type
        job_timeout 1_000
        polling max_poll_backoff: 1_000

        define_method(:perform, &perform)
      end
    end

    def run_lapsing_runner
      thread = Thread.new { lapsing_runner.run! }
      yield
    ensure
      lapsing_runner.stop!
      thread.join(5)
    end

    before { client.deploy_process(typed_bpmn_path) }

    context "when another worker let it lapse" do
      let(:lapsing_worker) do
        keys = activated_keys
        lapsing_worker_class { keys << job.key }
      end

      it "picks it up within a poll of the lease lapsing" do
        instance_key = create_typed_instance
        held_key = hold_one_job(timeout_ms: 1_000)

        run_lapsing_runner { wait_until(timeout: 10) { activated_keys.include?(held_key) } }

        expect(activated_keys).to eq([held_key])
      ensure
        cancel_instance(instance_key) if instance_key
      end
    end

    context "when it let the lease lapse itself" do
      let(:lapsing_worker) do
        keys = activated_keys
        lapsing_worker_class do
          keys << job.key
          complete! if keys.count(job.key) > 1 # the first activation returns unresolved
        end
      end

      before { lapsing_worker.complete_job_on_success false }

      it "is activated again once the lease lapses" do
        instance_key = nil

        run_lapsing_runner do
          instance_key = create_typed_instance
          wait_until(timeout: 10) { activated_keys.size >= 2 }
        end

        expect(activated_keys.uniq.size).to eq(1)
        expect(activated_keys.size).to eq(2)
      ensure
        cancel_instance(instance_key) if instance_key
      end
    end

    # The second job arrives by the stream while the first performs, and waits
    # in the buffer until its lease has lapsed.
    context "when it waits out its lease in the buffer" do
      let(:lapsing_worker) do
        activated = activated_keys
        performed = performed_job_keys
        lapsing_worker_class do
          performed << job.key
          next unless performed.size == 1

          deadline = Time.now + 10
          sleep 0.05 until activated.size >= 2 || Time.now > deadline
          sleep 1.5
        end
      end

      around { |example| isolate_busybee_hooks { example.run } }

      before do
        keys = activated_keys
        Busybee.on_job_activated { |job| keys << job.key }
      end

      it "still runs it, and warns as it starts" do
        instance_keys = []

        lines = capture_busybee_log do
          run_lapsing_runner do
            instance_keys << create_typed_instance
            wait_until(timeout: 10) { performed_job_keys.any? }
            instance_keys << create_typed_instance
            wait_until(timeout: 10) { performed_job_keys.size >= 2 }
          end
        end

        late = activated_keys[1]
        expect(performed_job_keys).to include(late)
        expect(lines).to include(
          match(/\AWARN \[busybee\] Starting #{lapsing_type} job ##{late} \d+ ms past its 1000 ms job_timeout\z/)
        )
      ensure
        instance_keys.each { |key| cancel_instance(key) }
      end
    end

    # A throttled pump leaves the stream too busy to take a burst of large jobs,
    # so the engine yields some of them, and those too go only to pollers.
    context "when the engine yields part of a burst its stream can't take" do
      let(:lapsing_worker) do
        keys = activated_keys
        lapsing_worker_class { keys << [job.key, job.source] }.tap do |worker|
          worker.job_timeout 600_000
          worker.streaming buffer_throttle: 200
        end
      end

      it "works every job of the burst, the yielded ones by poll" do
        instance_keys = Concurrent::Array.new

        run_lapsing_runner do
          wait_until(timeout: 5) { lapsing_runner.running? }
          pad = "x" * 64 * 1024
          Array.new(8) { Thread.new { 5.times { instance_keys << create_typed_instance(pad: pad) } } }.each(&:join)
          wait_until(timeout: 30) { activated_keys.size >= 40 }
        end

        expect([activated_keys.size, activated_keys.map(&:first).uniq.size]).to eq([40, 40])
        expect(activated_keys.map(&:last)).to include(:poll)
      ensure
        instance_keys.each { |key| cancel_instance(key) }
      end
    end
  end

  context "with no work" do
    it "exits cleanly when stopped with no pending jobs" do
      runner_thread = Thread.new { runner.run! }

      sleep 0.5
      expect(runner.running?).to be true

      runner.stop!
      runner_thread.join(5)

      expect(runner.running?).to be false
      expect(runner.stopping?).to be true
      expect(performed_job_keys).to be_empty
    end
  end

  private

  def create_job_instance
    request = Busybee::GRPC::CreateProcessInstanceRequest.new(
      bpmnProcessId: "job-process",
      version: -1,
      variables: "{}"
    )
    response = grpc_client.create_process_instance(request)
    response.processInstanceKey
  end

  def create_typed_instance(**variables)
    request = Busybee::GRPC::CreateProcessInstanceRequest.new(
      bpmnProcessId: "typed-job-process", version: -1, variables: { jobType: lapsing_type, **variables }.to_json
    )
    grpc_client.create_process_instance(request).processInstanceKey
  end

  # Activates the one job as another worker would, then lets its lease lapse.
  def hold_one_job(timeout_ms:)
    request = Busybee::GRPC::ActivateJobsRequest.new(
      type: lapsing_type, worker: "holder", maxJobsToActivate: 1, timeout: timeout_ms, requestTimeout: 5_000
    )
    grpc_client.activate_jobs(request).flat_map { |response| response.jobs.map(&:key) }.first ||
      raise("the holder found no job")
  end

  def cancel_instance(key)
    request = Busybee::GRPC::CancelProcessInstanceRequest.new(processInstanceKey: key)
    grpc_client.cancel_process_instance(request)
  rescue GRPC::NotFound
    # Already completed
  end

  def wait_until(timeout: 5, poll: 0.1)
    deadline = Time.now + timeout
    sleep poll until yield || Time.now > deadline
  end
end
