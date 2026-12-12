# frozen_string_literal: true

require "concurrent"

# A job whose job_timeout lapses while it waits its turn: it still runs, and the
# log says it started late. Job 1's perform outlasts the timeout, and job 2,
# waiting behind it, starts late and stops the worker.
RSpec.describe "a job starting past its job_timeout", :gateway do # rubocop:disable RSpec/DescribeClass
  let(:performed) { Concurrent::Array.new }
  let(:job_one_may_start) { Concurrent::Event.new.tap(&:set) }
  let(:worker_mode) { :streaming }

  let(:worker_class) do
    keys = performed
    may_start = job_one_may_start
    stop = -> { runner.stop! }
    mode = worker_mode
    Class.new(Busybee::Worker) do
      job_type "late_start"
      worker_mode mode

      define_method(:perform) do
        keys << job.key
        if job.key == 1
          may_start.wait(5)
          sleep 0.4 # the jobs behind it wait out their job_timeout meanwhile
        end
        stop.call if job.key == 2
      end
    end
  end

  let(:runtime_config) do
    Busybee::RuntimeConfig.new(job_timeout: 200, max_poll_backoff: 100).resolve_for(worker_class)
  end
  let(:runner) { Busybee::Runner.for(worker_class, runtime_config: runtime_config, client: gateway.client) }
  let(:stream_jobs) { Queue.new }

  around { |example| isolate_busybee_hooks { example.run } }

  before do
    gateway.on(:complete_job) { Busybee::GRPC::CompleteJobResponse.new }
    gateway.on(:fail_job) { Busybee::GRPC::FailJobResponse.new }
    jobs = stream_jobs
    gateway.on(:stream_activated_jobs) do
      Enumerator.new { |yielder| while (job = jobs.pop) do yielder << job end }
    end
  end

  after { stream_jobs.close }

  def job(key) = FaultInjectionGateway.activated_job(type: "late_start", key: key)
  def late_warnings(lines) = lines.grep(/\AWARN.*past its/)

  def late_warning_for(key)
    match(/\AWARN \[busybee\] Starting late_start job ##{key} \d+ ms past its 200 ms job_timeout\z/)
  end

  # Answers each poll in turn from answers (job keys), the last one ever after.
  def answer_polls(*answers)
    polls = Concurrent::AtomicFixnum.new(0)
    gateway.on(:activate_jobs) do
      keys = answers[[polls.increment, answers.size].min - 1]
      [Busybee::GRPC::ActivateJobsResponse.new(jobs: keys.map { job(_1) })]
    end
  end

  context "when it waits in the buffer" do
    let(:job_one_may_start) { Concurrent::Event.new }

    before do
      buffered = job_one_may_start
      Busybee.on_job_activated { |job| buffered.set if job.key == 3 }
      [1, 2, 3].each { |key| stream_jobs << job(key) }
    end

    it "runs it, and warns once it starts, but not for one handed back" do
      lines = capture_busybee_log { run_to_completion(seconds: 5) }

      aggregate_failures do
        expect(performed).to eq([1, 2])
        expect(gateway.received(:fail_job).map(&:jobKey)).to eq([3])
        expect(late_warnings(lines)).to match([late_warning_for(2)])
      end
    end
  end

  context "when it waits behind its batch on a polling worker" do
    let(:worker_mode) { :polling }

    before { answer_polls([1, 2]) }

    it "runs it, and warns once it starts" do
      lines = capture_busybee_log { run_to_completion(seconds: 5) }

      expect([performed, late_warnings(lines)]).to match([[1, 2], [late_warning_for(2)]])
    end
  end

  context "when it waits behind its batch from a hybrid worker's check" do
    let(:worker_mode) { :hybrid }

    before { answer_polls([], [1, 2], []) }

    it "runs it, and warns once it starts" do
      lines = capture_busybee_log { run_to_completion(seconds: 5) }

      expect([performed, late_warnings(lines)]).to match([[1, 2], [late_warning_for(2)]])
    end
  end
end
