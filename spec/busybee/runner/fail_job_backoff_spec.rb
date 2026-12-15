# frozen_string_literal: true

require "tmpdir"

# The backoff a failure sends when it names none: the worker's resolved
# fail_job_backoff (YAML per worker, YAML top level, the DSL, the gem default),
# whichever path fails the job.
RSpec.describe "a failed job's backoff on the wire", :gateway do # rubocop:disable RSpec/DescribeClass
  let(:dsl_backoff) { 7_000 }
  let(:yaml) { nil }
  let(:failing) { :raise }

  let(:worker_class) do
    how = failing
    dsl = dsl_backoff
    stub_const("BackoffWorker", Class.new(Busybee::Worker) do
      job_type "backoff"
      worker_mode :polling
      fail_job_backoff dsl if dsl

      define_method(:perform) do
        case how
        when :raise then raise "boom"
        when :fail then fail!("gave up")
        when :fail_with_backoff then fail!("gave up", backoff: 1)
        end
      end
    end)
  end

  let(:runtime_config) do
    yaml ? Busybee::RuntimeConfig.new(**Busybee::RuntimeConfig.parse_yaml(yaml_path)) : Busybee::RuntimeConfig.new
  end
  let(:yaml_path) { File.join(Dir.mktmpdir, "busybee.yml").tap { |path| File.write(path, yaml) } }
  let(:runner) { Busybee::Runner.for(worker_class, runtime_config: runtime_config, client: gateway.client) }

  around { |example| isolate_busybee_hooks { example.run } }

  before do
    polls = Concurrent::AtomicFixnum.new(0)
    gateway.on(:activate_jobs) do
      jobs = polls.increment == 1 ? [FaultInjectionGateway.activated_job(type: "backoff", key: 1)] : []
      [Busybee::GRPC::ActivateJobsResponse.new(jobs: jobs)]
    end
    gateway.on(:fail_job) { Busybee::GRPC::FailJobResponse.new }
    stop = -> { runner.stop! }
    Busybee.on_job_executed { stop.call }
  end

  def backoffs_sent
    expect(run_to_completion(seconds: 5)).to be_nil
    gateway.received(:fail_job).map(&:retryBackOff)
  end

  shared_examples "sends the resolved backoff" do |expected|
    context "when perform raises" do
      it("auto-fails with #{expected}") { expect(backoffs_sent).to eq([expected]) }
    end

    context "when perform calls fail!" do
      let(:failing) { :fail }

      it("sends #{expected}") { expect(backoffs_sent).to eq([expected]) }
    end

    context "when on_job_activated calls fail!" do
      let(:failing) { :none }

      before { Busybee.on_job_activated { |job| job.fail!("refused") } }

      it("sends #{expected}") { expect(backoffs_sent).to eq([expected]) }
    end

    context "when fail! names its own backoff" do
      let(:failing) { :fail_with_backoff }

      it("sends that one") { expect(backoffs_sent).to eq([1]) }
    end
  end

  context "with a per-worker YAML value" do
    let(:yaml) { "fail_job_backoff: 11111\nworkers:\n  - BackoffWorker:\n      fail_job_backoff: 22222\n" }

    it_behaves_like "sends the resolved backoff", 22_222
  end

  context "with a top-level YAML value" do
    let(:yaml) { "fail_job_backoff: 11111\n" }

    it_behaves_like "sends the resolved backoff", 11_111
  end

  context "with only the DSL value" do
    it_behaves_like "sends the resolved backoff", 7_000
  end

  context "with nothing configured" do
    let(:dsl_backoff) { nil }

    it_behaves_like "sends the resolved backoff", Busybee::Defaults::DEFAULT_FAIL_JOB_BACKOFF_MS
  end
end
