# frozen_string_literal: true

require "concurrent"
require "logger"

# Jobs the stream offers a buffered streaming worker as its stop begins. Job 1's
# perform stops the worker; job 7 or 8 arrives meanwhile.
RSpec.describe "a streaming worker's pump as a stop begins", :gateway do # rubocop:disable RSpec/DescribeClass
  let(:stream_jobs) { Queue.new }
  let(:activated) { Concurrent::Array.new }
  let(:not_executed) { Concurrent::Array.new }

  let(:worker_class) do
    stop = -> { runner.stop! }
    Class.new(Busybee::Worker) do
      job_type "pump_after_stop"
      worker_mode :streaming

      define_method(:perform) { stop.call }
    end
  end

  let(:runtime_config) { Busybee::RuntimeConfig.new.resolve_for(worker_class) }
  let(:runner) { Busybee::Runner::Streaming.new(worker_class, runtime_config: runtime_config, client: gateway.client) }

  around { |example| isolate_busybee_hooks { example.run } }

  before do
    gateway.on(:complete_job) { Busybee::GRPC::CompleteJobResponse.new }
    gateway.on(:fail_job) { Busybee::GRPC::FailJobResponse.new }
    jobs = stream_jobs
    gateway.on(:stream_activated_jobs) do
      Enumerator.new { |yielder| while (job = jobs.pop) do yielder << job end }
    end
    seen = activated
    Busybee.on_job_activated { |job| seen << job.key }
    closed = not_executed
    Busybee.on_job_not_executed { |job| closed << job.key }
    stream_jobs << job(1)
  end

  after { stream_jobs.close }

  def job(key) = FaultInjectionGateway.activated_job(type: "pump_after_stop", key: key)

  # Polls a condition another thread makes true, up to a bound.
  def within(seconds)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    sleep 0.005 until yield || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
  end

  # The window between the stop's claim and its announcement, held open until
  # the pump has read job 7.
  it "hands back a job the pump reads once the stop has begun" do
    offered = activated
    runner.when_stop_claimed do
      stream_jobs << job(7)
      within(1) { offered.include?(7) }
    end

    run_to_completion(seconds: 5)

    aggregate_failures do
      expect(gateway.received(:fail_job).map(&:jobKey)).to eq([7])
      expect(not_executed).to eq([7])
    end
  end

  # A job offered while the Stopping line is being written finds the stream
  # already closed, so the worker never takes it.
  it "closes its stream before it logs that it is stopping" do
    jobs = stream_jobs
    logger = Logger.new(File::NULL)
    logger.define_singleton_method(:info) do |line|
      next unless line.include?("Stopping")

      jobs << FaultInjectionGateway.activated_job(type: "pump_after_stop", key: 8)
      sleep 0.3 # long enough for an open stream to deliver it
    end
    Busybee.logger = logger

    run_to_completion(seconds: 5)

    expect([activated, gateway.received(:fail_job)]).to eq([[1], []])
  end
end
