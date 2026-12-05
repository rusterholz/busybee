# frozen_string_literal: true

require "concurrent"

# A multi-worker process stopping while one worker's on_worker_stop_requested
# is slow or hung, with a real client: every worker stops taking jobs at once,
# and the run ends by the workers' teardown deadline, not the hook's return.
RSpec.describe Busybee::Runner::Multi, "#stop!", :gateway do
  let(:release) { Concurrent::Event.new }
  let(:alpha_class) do
    stub_const("AlphaWorker", Class.new(Busybee::Worker) do
      job_type "alpha"
      worker_mode :streaming

      def perform = {}
    end)
  end
  let(:beta_class) do
    stub_const("BetaWorker", Class.new(Busybee::Worker) do
      job_type "beta"
      worker_mode :polling

      def perform = {}
    end)
  end
  let(:runner) { described_class.new([alpha_class, beta_class], client: gateway.client) }

  around { |example| isolate_busybee_hooks { example.run } }
  around { |example| with_shutdown_wait_timeout(300) { example.run } }

  before do
    gateway.on(:complete_job) { Busybee::GRPC::CompleteJobResponse.new }
    gateway.on(:activate_jobs) do
      sleep 0.02
      [Busybee::GRPC::ActivateJobsResponse.new(jobs: [])]
    end
  end

  after { release.set }

  def elapsed
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  end

  def polls(type) = gateway.received(:activate_jobs).count { |request| request.type == type }

  # Until the condition holds, for up to seconds: a handshake with threads the spec can't signal.
  def await(seconds = 3)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    sleep 0.005 until yield || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
  end

  # The first worker stays in a perform until the example releases it, so only
  # the stopping thread can run its on_worker_stop_requested, and it never
  # finishes its run to cascade a stop to the next worker.
  def keep_alpha_performing(performing)
    held = release
    gateway.on(:stream_activated_jobs) do
      Enumerator.new do |yielder|
        yielder << FaultInjectionGateway.activated_job(type: "alpha", key: 1)
        held.wait(5)
      end
    end
    Busybee.before_perform(worker_class: "AlphaWorker") { |_job| performing.set && held.wait(5) }
  end

  # Past the deadline, whichever thread runs it: the cascade's, or the worker's own.
  context "when one worker's stream ends and its sibling's on_worker_stop_requested is slow" do
    before do
      gateway.on(:stream_activated_jobs) { [] }
      Busybee.on_worker_stop_requested(worker_class: "BetaWorker") { |_status| sleep 0.5 }
    end

    it "returns from run! once it ends, both workers stopped under the first one's reason" do
      raised = :unset
      statuses = []
      took = elapsed { statuses = shutdown_statuses_from { raised = run_to_completion(seconds: 5) } }

      aggregate_failures do
        expect([raised, took]).to match([nil, be < 1.5])
        expect(statuses.map { |status| [status.worker_class, status.reason] }).
          to contain_exactly([alpha_class, :gateway_closed], [beta_class, :gateway_closed])
      end
    end
  end

  context "when the first worker's on_worker_stop_requested is slow" do
    let(:moments) { Concurrent::Array.new }
    let(:alpha_performing) { Concurrent::Event.new }

    before do
      keep_alpha_performing(alpha_performing)
      log = moments
      # Slow, and still running when the next worker is ready to stop: it ends
      # only once that worker has fired its own.
      Busybee.on_worker_stop_requested(worker_class: "AlphaWorker") do |_status|
        sleep hook_seconds
        await { log.any? }
      end
      %i[on_worker_stop_requested on_worker_stopping on_worker_shutdown].each do |moment|
        Busybee.public_send(moment, worker_class: "BetaWorker") { |_status| log << [moment, Thread.current] }
      end
    end

    # Returns how many times the polling worker asked for jobs while the slow
    # hook ran.
    def stop_during_polling
      threads = [start_run]
      threads << Thread.new { runner.stop!(reason: :sigterm) }
      polls_between(0.05, 0.15).tap { await { moments.size >= 3 } }
    ensure
      release.set
      threads&.each { |thread| thread.join(3) }
    end

    # Once the polling worker is asking for jobs and the first worker is in its perform.
    def start_run = Thread.new { runner.run! }.tap { await { polls("beta") >= 2 && alpha_performing.set? } }

    def polls_between(from, to)
      sleep from
      before = polls("beta")
      sleep to - from
      polls("beta") - before
    end

    context "when it ends within the next worker's deadline" do
      let(:hook_seconds) { 0.15 }

      # The next worker, ready to stop, doesn't wait for its turn behind the slow hook.
      it "closes every worker's intake before that hook runs, and the next announces its own stop" do
        polls_during_hook = stop_during_polling
        announcer, own = moments.first(2).map(&:last)

        expect([polls_during_hook, moments.map(&:first), announcer.equal?(own)]).
          to eq([0, %i[on_worker_stop_requested on_worker_stopping on_worker_shutdown], true])
      end
    end
  end

  # The polling worker is mid-batch when the stop comes, and its turn on the
  # stopping thread is stuck behind the first worker's hung hook.
  context "when the first worker's on_worker_stop_requested hangs" do
    let(:moments) { Concurrent::Array.new }
    let(:performing) { Concurrent::Event.new }
    let(:alpha_performing) { Concurrent::Event.new }
    let(:beta_thread) { Concurrent::AtomicReference.new }

    before do
      keep_alpha_performing(alpha_performing)
      gateway.on(:fail_job) { Busybee::GRPC::FailJobResponse.new }
      batch = [1, 2].map { |key| FaultInjectionGateway.activated_job(type: "beta", key: key) }
      gateway.on(:activate_jobs) do |request|
        sleep 0.02
        jobs = request.type == "beta" ? batch.shift(2) : []
        [Busybee::GRPC::ActivateJobsResponse.new(jobs: jobs)]
      end
      held = release
      started = performing
      beta = runner.runners.last
      own = beta_thread
      Busybee.on_worker_stop_requested(worker_class: "AlphaWorker") { |_status| held.wait(5) }
      # The first job is in perform until the stop is claimed, so the second is left to hand back.
      Busybee.before_perform(worker_class: "BetaWorker") do |_job|
        own.set(Thread.current)
        started.set
        await { beta.stopping? }
      end
      log = moments
      %i[on_worker_stop_requested on_worker_stopping on_worker_shutdown on_job_not_executed].each do |moment|
        Busybee.public_send(moment, worker_class: "BetaWorker") { |_target| log << [moment, Thread.current] }
      end
    end

    it "lets the next worker fire its own moments on its own thread, in order, once each" do
      run_thread = Thread.new { runner.run! }
      await { performing.set? && alpha_performing.set? }
      stopper = Thread.new { runner.stop!(reason: :sigterm) }
      await { moments.size >= 4 }

      expect([moments.map(&:first), moments.map(&:last).uniq, stopper.alive?]).
        to eq([%i[on_worker_stop_requested on_job_not_executed on_worker_stopping on_worker_shutdown],
               [beta_thread.get], true])
    ensure
      release.set
      [run_thread, stopper].compact.each { |thread| thread.join(3) }
    end
  end
end
