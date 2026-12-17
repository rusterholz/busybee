# frozen_string_literal: true

require "concurrent"

# A hybrid worker against a gateway, past its start-up drain: whether it keeps
# polling, when, and what it does with its stream meanwhile.
RSpec.describe "a hybrid worker polling for the whole of its run", :gateway do # rubocop:disable RSpec/DescribeClass
  let(:performed) { Concurrent::Array.new }

  let(:worker_class) do
    keys = performed
    Class.new(Busybee::Worker) do
      job_type "polling_hybrid"
      worker_mode :hybrid

      define_method(:perform) { keys << job.key }
    end
  end

  let(:max_poll_backoff) { 100 }
  let(:runtime_config) do
    Busybee::RuntimeConfig.new(max_poll_backoff: max_poll_backoff).resolve_for(worker_class)
  end
  let(:runner) { Busybee::Runner::Hybrid.new(worker_class, runtime_config: runtime_config, client: gateway.client) }

  # Jobs pushed here reach the worker's stream; closing it ends the stream.
  let(:stream_jobs) { Queue.new }
  let(:poll_times) { Concurrent::Array.new }

  around { |example| isolate_busybee_hooks { example.run } }

  before do
    gateway.on(:complete_job) { Busybee::GRPC::CompleteJobResponse.new }
    jobs = stream_jobs
    gateway.on(:stream_activated_jobs) do
      Enumerator.new { |yielder| while (job = jobs.pop) do yielder << job end }
    end
  end

  after { stream_jobs.close }

  def job(key) = FaultInjectionGateway.activated_job(type: "polling_hybrid", key: key)
  def response(*keys) = Busybee::GRPC::ActivateJobsResponse.new(jobs: keys.map { job(_1) })
  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  def gaps = poll_times.each_cons(2).map { |earlier, later| later - earlier }

  # Answers each poll in turn from answers (job keys, or :raise), stopping the
  # runner at the poll after the last.
  def answer_polls(*answers)
    gateway.on(:activate_jobs) do
      poll_times << now
      answer = answers[poll_times.size - 1]
      raise GRPC::Unavailable, "broker went away" if answer == :raise

      runner.stop! if answer.nil?
      [response(*answer)]
    end
  end

  it "keeps polling after its drain comes back empty, pausing between empty answers" do
    answer_polls([], [], [])

    run_to_completion(seconds: 5)

    expect([poll_times.size, gaps.min]).to match([4, be >= 0.09])
  end

  it "works a job a later poll finds" do
    answer_polls([], [], 31)

    run_to_completion(seconds: 5)

    expect(performed).to eq([31])
  end

  context "with a cap long enough to tell a pause from none" do
    let(:max_poll_backoff) { 500 }

    it "polls again at once after an answer with jobs, and pauses after an empty one" do
      answer_polls(41, [])

      run_to_completion(seconds: 5)

      expect(gaps).to match([be < 0.25, be >= 0.45])
    end
  end

  it "polls only once the stream jobs buffered when a poll falls due are worked" do
    keys = performed
    worker_class.define_method(:perform) do
      sleep 0.15 # past the poll's due time, with jobs still buffered
      keys << job.key
    end
    buffered_at_poll = Concurrent::Array.new
    gateway.on(:activate_jobs) do
      poll_times << now
      buffered_at_poll << performed.dup
      [51, 52, 53].each { stream_jobs << job(_1) } if poll_times.size == 1
      runner.stop! if poll_times.size == 2
      [Busybee::GRPC::ActivateJobsResponse.new(jobs: [])]
    end

    run_to_completion(seconds: 5)

    expect(buffered_at_poll.last).to eq([51, 52, 53])
  end

  context "with a cap far longer than the example" do
    let(:max_poll_backoff) { 30_000 }

    it "works stream jobs as they arrive while it waits to poll" do
      stop = -> { runner.stop! }
      worker_class.define_method(:perform) { stop.call }
      gateway.on(:activate_jobs) do
        poll_times << now
        stream_jobs << job(61)
        [Busybee::GRPC::ActivateJobsResponse.new(jobs: [])]
      end

      expect(run_to_completion(seconds: 5)).to be_nil
    end

    it "stops at once while it waits to poll" do
      polled = Concurrent::Event.new
      gateway.on(:activate_jobs) do
        polled.set
        [Busybee::GRPC::ActivateJobsResponse.new(jobs: [])]
      end
      stopper = Thread.new { polled.wait(5) && runner.stop! }

      started = now
      run_to_completion(seconds: 5)
      stopper.join

      expect(now - started).to be < 2
    end
  end

  context "when the gateway refuses its polls with backpressure" do
    it "works stream jobs as they arrive while it backs off" do
      worker_class.backpressure_delay 30_000
      stop = -> { runner.stop! }
      worker_class.define_method(:perform) { stop.call }
      gateway.on(:activate_jobs) do
        stream_jobs << job(71)
        raise GRPC::ResourceExhausted, "broker under pressure"
      end

      status = shutdown_status_from { expect(run_to_completion(seconds: 5)).to be_nil }

      expect(status).to have_attributes(backpressure_count: 1, total_job_count: 1)
    end

    context "with a cap long enough to tell the backoff's steps apart" do
      let(:max_poll_backoff) { 4_000 }

      it "leaves the pause between empty polls where it was" do
        worker_class.backpressure_delay 1
        refused = false
        gateway.on(:activate_jobs) do
          poll_times << now
          if poll_times.size == 2
            refused = true
            raise GRPC::ResourceExhausted, "broker under pressure"
          end
          runner.stop! if poll_times.size == 3
          [response]
        end

        run_to_completion(seconds: 5)

        expect([refused, gaps]).to match([true, [be_between(0.7, 1.7), be < 0.5]]) # the step after 1 s is 2 s
      end
    end
  end

  # Polls after a pause alternate with the immediate empty poll a found job
  # brings: odd polls past the first are the paused ones.
  describe "the warning that polls find what the stream doesn't" do
    let(:worker_class) do
      stub_const("WatchedWorker", Class.new(Busybee::Worker) do
        job_type "polling_hybrid"
        worker_mode :hybrid

        def perform; end
      end)
    end

    def warnings_from(answers)
      capture_busybee_log do
        answer_polls(*answers)
        run_to_completion(seconds: 5)
      end.grep(/\AWARN.*job stream/)
    end

    # 1 drain, 2 the paused poll the drain's leftovers may answer, then pairs
    def paused_answers(*finds) = [[], [1]] + finds.flat_map { |keys| [[], keys] }

    it "warns at the second paused poll in a row to find jobs, and again at each doubling" do
      warnings = warnings_from(paused_answers([2], [3, 4], [5], [6]))

      readings = "it may be disconnected, or jobs are timing out or yielding"
      expect(warnings).to eq(
        [[3, 2], [5, 4]].map do |jobs, polls|
          "WARN [busybee] Found #{jobs} polling_hybrid jobs over #{polls} polls " \
            "with none from WatchedWorker's job stream: #{readings}"
        end
      )
    end

    it "starts counting again after a paused poll that finds nothing" do
      expect(warnings_from(paused_answers([2], [], [3]))).to be_empty
    end

    it "starts counting again after a job from the stream" do
      gateway.on(:activate_jobs) do
        poll_times << now
        stream_jobs << job(90) if poll_times.size == 5 # between the two paused polls that find jobs
        answer = paused_answers([2], [3])[poll_times.size - 1]
        runner.stop! if answer.nil?
        [response(*answer)]
      end

      warnings = capture_busybee_log { run_to_completion(seconds: 5) }.grep(/\AWARN.*job stream/)

      expect(warnings).to be_empty
    end
  end

  it "stops as a gateway event when a later poll fails outside backpressure" do
    answer_polls([], :raise)
    raised = nil

    status = shutdown_status_from { raised = run_to_completion(seconds: 5) }

    aggregate_failures do
      expect(raised).to be_a(Busybee::GRPC::Error)
      expect(status.reason).to eq(:gateway_error)
    end
  end
end
