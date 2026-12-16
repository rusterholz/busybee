# frozen_string_literal: true

require "concurrent"
require "json"

# With complete_job_on_success off, perform's return value is not the job's
# result: a later complete! sends, and is checked on, its own vars.
RSpec.describe "a worker that completes its own jobs", :gateway do # rubocop:disable RSpec/DescribeClass
  let(:returned) { { draft: 1 } }

  let(:worker_class) do
    value = returned
    stub_const("SelfCompletingWorker", Class.new(Busybee::Worker) do
      job_type "self_completing"
      worker_mode :polling
      complete_job_on_success false
      output :done, required: false
      output :draft, required: false

      define_method(:perform) { value }
    end)
  end

  let(:runner) { Busybee::Runner.for(worker_class, runtime_config: Busybee::RuntimeConfig.new, client: gateway.client) }
  let(:seen) { Concurrent::Hash.new }

  around { |example| isolate_busybee_hooks { example.run } }

  before do
    polls = Concurrent::AtomicFixnum.new(0)
    gateway.on(:activate_jobs) do
      jobs = polls.increment == 1 ? [FaultInjectionGateway.activated_job(type: "self_completing", key: 1)] : []
      [Busybee::GRPC::ActivateJobsResponse.new(jobs: jobs)]
    end
    gateway.on(:complete_job) { Busybee::GRPC::CompleteJobResponse.new }
    gateway.on(:fail_job) { Busybee::GRPC::FailJobResponse.new }
    stop = -> { runner.stop! }
    Busybee.on_job_executed do |job|
      seen[:executed] = job.result
      stop.call
    end
  end

  def run_job
    expect(run_to_completion(seconds: 5)).to be_nil
  end

  def vars_sent = gateway.received(:complete_job).map { |request| JSON.parse(request.variables) }

  context "when after_perform completes the job" do
    before do
      Busybee.after_perform do |job|
        seen[:before_complete] = job.result
        job.complete!(done: true)
        seen[:after_complete] = job.result
      end
    end

    it "sends the vars complete! is given, not perform's return, and warns of nothing discarded" do
      lines = capture_busybee_log { run_job }

      expect(vars_sent).to eq([{ "done" => true }])
      expect(lines.grep(/Discarding/)).to be_empty
    end

    it "shows no result until complete!, then its vars" do
      run_job

      expect(seen).to match(before_complete: nil, after_complete: { "done" => true }, executed: { "done" => true })
    end

    context "when perform's return breaks the output contract" do
      let(:returned) { { done: true, surprise: "undeclared" } }

      it "completes with valid vars all the same" do
        run_job

        expect(gateway.received(:fail_job)).to be_empty
        expect(vars_sent).to eq([{ "done" => true }])
      end
    end
  end

  %i[around_perform around_job_execution].each do |type|
    context "when #{type} reads perform.call" do
      before do
        Busybee.public_send(type) do |job, perform|
          seen[:perform_call] = perform.call
          seen[:job_result] = job.result
          job.complete!(done: true)
        end
      end

      it "gets perform's own Hash, as perform returned it" do
        run_job

        expect(seen[:perform_call]).to equal(returned)
        expect(seen[:job_result]).to be_nil
      end

      context "when perform returns something other than a Hash" do
        let(:returned) { :handed_off }

        it "gets that value" do
          run_job

          expect(seen[:perform_call]).to eq(:handed_off)
        end
      end
    end

    context "when #{type} completes the job before perform could run" do
      before do
        Busybee.public_send(type) do |job, perform|
          job.complete!(done: "early")
          seen[:perform_call] = perform.call
        end
      end

      it "gets the job's result from perform.call" do
        run_job

        expect(seen[:perform_call]).to eq("done" => "early")
        expect(vars_sent).to eq([{ "done" => "early" }])
      end
    end
  end

  context "when around_perform completes the job after perform returned" do
    before do
      Busybee.around_job_execution { |_job, perform| seen[:perform_call] = perform.call }
      Busybee.around_perform do |job, perform|
        perform.call
        job.complete!(done: true)
      end
    end

    it "still hands around_job_execution perform's own value, not the vars sent" do
      run_job

      expect(seen[:perform_call]).to equal(returned)
      expect(vars_sent).to eq([{ "done" => true }])
    end
  end
end
