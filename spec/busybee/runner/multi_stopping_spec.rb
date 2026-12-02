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

  context "when one worker's stream ends and its sibling's on_worker_stop_requested hangs" do
    before do
      gateway.on(:stream_activated_jobs) { [] }
      held = release
      Busybee.on_worker_stop_requested(worker_class: "BetaWorker") { |_status| held.wait(3) }
    end

    it "returns from run! by the deadline, both workers stopped under the first one's reason" do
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

    before do
      gateway.on(:stream_activated_jobs) do
        Enumerator.new { |_yielder| release.wait(5) }
      end
      log = moments
      Busybee.on_worker_stop_requested(worker_class: "AlphaWorker") { |_status| sleep hook_seconds }
      %i[on_worker_stop_requested on_worker_stopping on_worker_shutdown].each do |moment|
        Busybee.public_send(moment, worker_class: "BetaWorker") { |_status| log << [moment, Thread.current] }
      end
    end

    # Returns how many times the polling worker asked for jobs while the slow
    # hook ran.
    def stop_during_polling
      threads = [Thread.new { runner.run! }]
      sleep 0.01 until polls("beta") >= 2
      threads << Thread.new { runner.stop!(reason: :sigterm) }
      polls_during_hook = polls_between(0.05, 0.15)
      threads.each { |thread| thread.join(3) }
      polls_during_hook
    ensure
      release.set
    end

    def polls_between(from, to)
      sleep from
      before = polls("beta")
      sleep to - from
      polls("beta") - before
    end

    context "when it ends within the next worker's deadline" do
      let(:hook_seconds) { 0.15 }

      # The stopping thread, or a cascade from the first worker's end, whichever
      # gets there first; never the worker's own thread, which runs the rest.
      it "closes every worker's intake before that hook runs, then announces the next from the stopping side" do
        polls_during_hook = stop_during_polling
        announcer, own = moments.first(2).map(&:last)

        expect([polls_during_hook, moments.map(&:first), announcer.equal?(own)]).
          to eq([0, %i[on_worker_stop_requested on_worker_stopping on_worker_shutdown], false])
      end
    end

    context "when it runs past the next worker's deadline" do
      let(:hook_seconds) { 0.6 }

      # A slow on_worker_stopping keeps the first worker's run, and so its
      # cascade, from announcing the second worker's stop sooner.
      before { Busybee.on_worker_stopping(worker_class: "AlphaWorker") { |_status| sleep 0.5 } }

      it "lets the next worker finish its stop without its on_worker_stop_requested" do
        stop_during_polling

        expect(moments.map(&:first)).to eq(%i[on_worker_stopping on_worker_shutdown])
      end
    end
  end
end
