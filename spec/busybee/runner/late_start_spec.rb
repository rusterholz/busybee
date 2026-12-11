# frozen_string_literal: true

require "concurrent"

# A buffered job whose job_timeout lapses while it waits: it still runs, and the
# log says it started late. Job 1's perform outlasts the timeout, job 2 then
# starts late and stops the worker, and job 3 is handed back, late too.
RSpec.describe "a job starting past its job_timeout", :gateway do # rubocop:disable RSpec/DescribeClass
  let(:performed) { Concurrent::Array.new }
  let(:all_buffered) { Concurrent::Event.new }

  let(:worker_class) do
    keys = performed
    buffered = all_buffered
    stop = -> { runner.stop! }
    Class.new(Busybee::Worker) do
      job_type "late_start"
      worker_mode :streaming

      define_method(:perform) do
        keys << job.key
        if job.key == 1
          buffered.wait(5)
          sleep 0.4 # the other two wait out their job_timeout meanwhile
        end
        stop.call if job.key == 2
      end
    end
  end

  let(:runtime_config) { Busybee::RuntimeConfig.new(job_timeout: 200).resolve_for(worker_class) }
  let(:runner) { Busybee::Runner::Streaming.new(worker_class, runtime_config: runtime_config, client: gateway.client) }
  let(:stream_jobs) { Queue.new }

  around { |example| isolate_busybee_hooks { example.run } }

  before do
    gateway.on(:complete_job) { Busybee::GRPC::CompleteJobResponse.new }
    gateway.on(:fail_job) { Busybee::GRPC::FailJobResponse.new }
    jobs = stream_jobs
    gateway.on(:stream_activated_jobs) do
      Enumerator.new { |yielder| while (job = jobs.pop) do yielder << job end }
    end
    buffered = all_buffered
    Busybee.on_job_activated { |job| buffered.set if job.key == 3 }
    [1, 2, 3].each { |key| stream_jobs << FaultInjectionGateway.activated_job(type: "late_start", key: key) }
  end

  after { stream_jobs.close }

  it "runs it, and warns once it starts, but not for one handed back" do
    lines = capture_busybee_log { run_to_completion(seconds: 5) }

    aggregate_failures do
      expect(performed).to eq([1, 2])
      expect(gateway.received(:fail_job).map(&:jobKey)).to eq([3])
      expect(lines.grep(/\AWARN.*past its/)).
        to match([match(/\AWARN \[busybee\] Starting late_start job #2 \d+ ms past its 200 ms job_timeout\z/)])
    end
  end
end
