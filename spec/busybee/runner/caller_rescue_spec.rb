# frozen_string_literal: true

require "busybee/testing"

# A run, or a batch handed to a test worker, from inside a caller's own rescue
# clause: the exception that clause is handling belongs to the caller, so the
# teardown and the job's closing work read only what the run itself raised.
RSpec.describe "a worker run from inside a caller's rescue" do # rubocop:disable RSpec/DescribeClass
  let(:client) { build_test_client }
  let(:worker_class) do
    Class.new(Busybee::Worker) do
      job_type "caller_rescue"
      strict_outputs false

      def perform = {}
    end
  end
  let(:jobs) { [1, 2].map { |key| build_test_job(type: "caller_rescue", key: key, client: client) } }

  around { |example| isolate_busybee_hooks { example.run } }

  def handling(error)
    raise error
  rescue Exception # rubocop:disable Lint/RescueException
    yield
  end

  it "stops a polling run on its own stop, the fire alarm quiet and no error reported" do
    config = Busybee::RuntimeConfig.new(worker_mode: :polling)
    runner = Busybee::Runner::Polling.new(worker_class, runtime_config: config, client: client)
    client.on(:activate_jobs) do |_request|
      runner.stop!(reason: :sigterm)
      []
    end
    status = shutdown_status_from { handling(NoMemoryError.new("the caller's")) { runner.run! } }

    expect([Busybee::Runner.exit_immediately?, status.reason, status.error]).to eq([false, :sigterm, nil])
  end

  it "runs a test worker's batch to completion and stops it on its own stop" do
    worker = start_test_worker(worker_class, client: client)
    handling(Busybee::Worker::Shutdown.new("the caller's")) do
      worker.activate(jobs)
      worker.stop!
    end

    expect([worker.stop_reason, jobs.map(&:status)]).to eq([:signal, %i[complete complete]])
  end

  it "leaves the fire alarm quiet after a job run inside a caller's rescue of a NoMemoryError" do
    worker = start_test_worker(worker_class, client: client)
    handling(NoMemoryError.new("the caller's")) { worker.activate(jobs) }

    expect([Busybee::Runner.exit_immediately?, jobs.map(&:status)]).to eq([false, %i[complete complete]])
  ensure
    worker&.stop! unless worker&.stopping?
  end

  def shutdown_status_from
    captured = []
    Busybee.on_worker_shutdown { |status| captured << status }
    yield
    captured.first
  end
end
