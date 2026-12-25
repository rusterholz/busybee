# frozen_string_literal: true

require "concurrent"
require "securerandom"

require "busybee/runner/polling"
require "busybee/testing/helpers"

# A stopping worker hands its unstarted jobs back to the real engine, which
# raises an incident for a handback carrying no retries.
RSpec.describe "Handing jobs back during a stop", :integration do
  subject(:runner) { Busybee::Runner::Polling.new(worker_class, runtime_config: runtime_config, client: client) }

  let(:client) { local_busybee_client }
  let(:runtime_config) { Busybee::RuntimeConfig.new.resolve_for(worker_class) }
  let(:job_type) { "no-retries-#{SecureRandom.hex(4)}" }
  let(:performed_keys) { Concurrent::Array.new }
  let(:runner_ref) { Concurrent::AtomicReference.new }

  # Its first job stops the runner, so the rest of the batch goes back unworked.
  let(:worker_class) do
    type = job_type
    keys = performed_keys
    ref = runner_ref
    Class.new(Busybee::Worker) do
      job_type type
      polling max_jobs: 2, request_timeout: 1_000
      fail_job_backoff 100

      define_method(:perform) do
        keys << job.key
        ref.get.stop!
      end
    end
  end

  around do |example|
    original = Busybee.credential_type
    Busybee.credential_type = :insecure
    example.run
    Busybee.credential_type = original
  end

  before { client.deploy_process(File.expand_path("../../fixtures/no_retries_process.bpmn", __dir__)) }

  it "gives a job with no retries left one, so it comes back instead of raising an incident" do
    instance_keys = Array.new(2) { client.start_instance("no-retries-process", vars: { jobType: job_type }) }
    sleep 0.5 # both jobs created, so one poll takes the pair
    runner_ref.set(runner)
    expect(Thread.new { runner.run! }.join(10)).to be_truthy

    back = Busybee::Testing::Helpers.activate_jobs_raw(job_type, max_jobs: 2)
    expect([performed_keys.length, back.map(&:retries)]).to eq([1, [1]])
  ensure
    instance_keys&.each { |key| client.cancel_instance(key, ignore_missing: true) }
  end
end
