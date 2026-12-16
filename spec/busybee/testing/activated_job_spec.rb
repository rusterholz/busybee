# frozen_string_literal: true

require "active_support/core_ext/numeric/time"
require "json"

require "busybee/testing/activated_job"

RSpec.describe Busybee::Testing::ActivatedJob do
  subject(:job) { described_class.new(raw_job, client: client) }

  let(:raw_job) do
    # Using plain double since protobuf generates accessors dynamically.
    # Field names verified against proto/gateway.proto ActivatedJob message.
    # rubocop:disable RSpec/VerifiedDoubles
    double(
      "Busybee::GRPC::ActivatedJob",
      key: 12_345,
      type: "process-order",
      processInstanceKey: 67_890,
      bpmnProcessId: "order-workflow",
      variables: '{"foo": "bar", "count": 42}',
      customHeaders: '{"task_type": "process_order"}',
      retries: 3,
      priority: 40,
      businessId: "ORD-1",
      deadline: 1640000000000
    )
    # rubocop:enable RSpec/VerifiedDoubles
  end
  let(:client) { instance_double(Busybee::GRPC::Gateway::Stub) }

  describe "#key" do
    it "returns the job key" do
      expect(job.key).to eq(12_345)
    end
  end

  describe "#type" do
    it "returns the job type" do
      expect(job.type).to eq("process-order")
    end
  end

  describe "#process_instance_key" do
    it "returns the process instance key" do
      expect(job.process_instance_key).to eq(67_890)
    end
  end

  describe "#bpmn_process_id" do
    it "returns the BPMN process ID" do
      expect(job.bpmn_process_id).to eq("order-workflow")
    end
  end

  describe "#retries" do
    it "returns the retry count" do
      expect(job.retries).to eq(3)
    end
  end

  describe "#priority" do
    it "returns the job's priority" do
      expect(job.priority).to eq(40)
    end
  end

  describe "#process_instance_business_id" do
    it "returns the process instance's business ID" do
      expect(job.process_instance_business_id).to eq("ORD-1")
    end

    it "returns nil when the job arrived without one" do
      allow(raw_job).to receive(:businessId).and_return("")

      expect(job.process_instance_business_id).to be_nil
    end
  end

  describe "#deadline" do
    it "returns the deadline timestamp" do
      expect(job.deadline).to eq(1640000000000)
    end
  end

  describe "#variables" do
    it "parses and returns variables" do
      expect(job.variables).to eq("foo" => "bar", "count" => 42)
    end

    it "returns HashWithIndifferentAccess" do
      expect(job.variables).to be_a(ActiveSupport::HashWithIndifferentAccess)
      expect(job.variables[:foo]).to eq("bar")
      expect(job.variables["foo"]).to eq("bar")
    end

    it "supports method-style access" do
      expect(job.variables.foo).to eq("bar")
    end

    it "returns a frozen hash" do
      expect(job.variables).to be_frozen
    end

    it "memoizes the result" do
      vars1 = job.variables
      vars2 = job.variables
      expect(vars1.object_id).to eq(vars2.object_id)
    end
  end

  describe "#headers" do
    it "parses and returns custom headers" do
      expect(job.headers).to eq("task_type" => "process_order")
    end

    it "returns HashWithIndifferentAccess" do
      expect(job.headers).to be_a(ActiveSupport::HashWithIndifferentAccess)
      expect(job.headers[:task_type]).to eq("process_order")
      expect(job.headers["task_type"]).to eq("process_order")
    end

    it "supports method-style access" do
      expect(job.headers.task_type).to eq("process_order")
    end

    it "returns a frozen hash" do
      expect(job.headers).to be_frozen
    end

    it "memoizes the result" do
      headers1 = job.headers
      headers2 = job.headers
      expect(headers1.object_id).to eq(headers2.object_id)
    end
  end

  describe "#expect_variables" do
    it "passes when variables include expected values" do
      expect { job.expect_variables("foo" => "bar") }.not_to raise_error
    end

    it "fails when variables do not include expected values" do
      expect { job.expect_variables("foo" => "wrong") }.to raise_error(RSpec::Expectations::ExpectationNotMetError)
    end

    it "returns self for chaining" do
      expect(job.expect_variables("foo" => "bar")).to be(job)
    end
  end

  describe "#expect_headers" do
    it "passes when headers include expected values" do
      expect { job.expect_headers("task_type" => "process_order") }.not_to raise_error
    end

    it "fails when headers do not include expected values" do
      expect { job.expect_headers("task_type" => "wrong") }.to raise_error(RSpec::Expectations::ExpectationNotMetError)
    end

    it "returns self for chaining" do
      expect(job.expect_headers("task_type" => "process_order")).to be(job)
    end
  end

  describe "#mark_completed" do
    it "sends CompleteJobRequest to client" do
      expect(client).to receive(:complete_job).with( # rubocop:disable RSpec/MessageSpies
        an_instance_of(Busybee::GRPC::CompleteJobRequest)
      )
      job.mark_completed
    end

    it "includes variables when provided" do
      expect(client).to receive(:complete_job) do |request| # rubocop:disable RSpec/MessageSpies
        expect(JSON.parse(request.variables)).to eq("result" => "success")
      end
      job.mark_completed(result: "success")
    end

    it "returns self" do
      allow(client).to receive(:complete_job)
      expect(job.mark_completed).to be(job)
    end
  end

  describe "#and_complete" do
    it "is an alias for mark_completed" do
      expect(client).to receive(:complete_job) # rubocop:disable RSpec/MessageSpies
      job.and_complete
    end
  end

  describe "#mark_failed" do
    it "sends FailJobRequest to client" do
      expect(client).to receive(:fail_job).with( # rubocop:disable RSpec/MessageSpies
        an_instance_of(Busybee::GRPC::FailJobRequest)
      )
      job.mark_failed
    end

    it "includes message and retries when provided" do
      expect(client).to receive(:fail_job) do |request| # rubocop:disable RSpec/MessageSpies
        expect(request.errorMessage).to eq("Something went wrong")
        expect(request.retries).to eq(2)
      end
      job.mark_failed("Something went wrong", retries: 2)
    end

    it "spends one of the job's retries when given none, as Busybee::Job#fail! does" do
      expect(client).to receive(:fail_job) do |request| # rubocop:disable RSpec/MessageSpies
        expect(request.retries).to eq(2)
        expect(request.retryBackOff).to eq(0)
      end
      job.mark_failed("Something went wrong")
    end

    it "sends an explicit retries: 0, raising an incident" do
      expect(client).to receive(:fail_job) do |request| # rubocop:disable RSpec/MessageSpies
        expect(request.retries).to eq(0)
      end
      job.mark_failed("Order is corrupt", retries: 0)
    end

    it "sends any other explicit retries as given" do
      expect(client).to receive(:fail_job) do |request| # rubocop:disable RSpec/MessageSpies
        expect(request.retries).to eq(5)
      end
      job.mark_failed("Rate limited", retries: 5)
    end

    it "sends no fewer than zero retries" do
      spent = described_class.new(Busybee::GRPC::ActivatedJob.new(key: 1, retries: 0), client: client)
      expect(client).to receive(:fail_job) do |request| # rubocop:disable RSpec/MessageSpies
        expect(request.retries).to eq(0)
      end
      spent.mark_failed
    end
  end

  describe "#and_fail" do
    it "is an alias for mark_failed" do
      expect(client).to receive(:fail_job) # rubocop:disable RSpec/MessageSpies
      job.and_fail
    end
  end

  describe "#throw_error_event" do
    it "sends ThrowErrorRequest to client" do
      expect(client).to receive(:throw_error).with( # rubocop:disable RSpec/MessageSpies
        an_instance_of(Busybee::GRPC::ThrowErrorRequest)
      )
      job.throw_error_event("ERROR_CODE")
    end

    it "includes code and message" do
      expect(client).to receive(:throw_error) do |request| # rubocop:disable RSpec/MessageSpies
        expect(request.errorCode).to eq("VALIDATION_FAILED")
        expect(request.errorMessage).to eq("Invalid input")
      end
      job.throw_error_event("VALIDATION_FAILED", "Invalid input")
    end
  end

  describe "#and_throw_error_event" do
    it "is an alias for throw_error_event" do
      expect(client).to receive(:throw_error) # rubocop:disable RSpec/MessageSpies
      job.and_throw_error_event("CODE")
    end
  end

  describe "#update_retries" do
    it "sends UpdateJobRetriesRequest to client" do
      expect(client).to receive(:update_job_retries).with( # rubocop:disable RSpec/MessageSpies
        an_instance_of(Busybee::GRPC::UpdateJobRetriesRequest)
      )
      job.update_retries(5)
    end
  end

  describe "#update_priority" do
    it "sends UpdateJobPriorityRequest to client and returns self" do
      allow(client).to receive(:update_job_priority)

      expect(job.update_priority(90)).to be(job)
      expect(client).to have_received(:update_job_priority).with(
        an_instance_of(Busybee::GRPC::UpdateJobPriorityRequest).and(having_attributes(jobKey: 12_345, priority: 90))
      )
    end
  end

  describe "#update_timeout" do
    it "sends UpdateJobTimeoutRequest to client" do
      expect(client).to receive(:update_job_timeout).with( # rubocop:disable RSpec/MessageSpies
        an_instance_of(Busybee::GRPC::UpdateJobTimeoutRequest)
      )
      job.update_timeout(30_000)
    end

    it "passes an Integer through as milliseconds" do
      expect(client).to receive(:update_job_timeout).with( # rubocop:disable RSpec/MessageSpies
        having_attributes(timeout: 30_000)
      )
      job.update_timeout(30_000)
    end

    # to_i on a Duration yields seconds, so this arrived a thousand times short.
    it "converts an ActiveSupport::Duration to milliseconds" do
      expect(client).to receive(:update_job_timeout).with( # rubocop:disable RSpec/MessageSpies
        having_attributes(timeout: 300_000)
      )
      job.update_timeout(5.minutes)
    end

    it "takes a numeric String, as Busybee::Job#update_timeout does" do
      allow(client).to receive(:update_job_timeout)

      job.update_timeout("120000")

      expect(client).to have_received(:update_job_timeout).with(having_attributes(timeout: 120_000))
    end

    # Each would otherwise reach the wire as 0 or below, ending the job's lease at once.
    [nil, "abc", -5, 0].each do |bad|
      it "refuses #{bad.inspect}, sending nothing" do
        allow(client).to receive(:update_job_timeout)

        expect { job.update_timeout(bad) }.to raise_error(ArgumentError, /job_timeout/)
        expect(client).not_to have_received(:update_job_timeout)
      end
    end
  end
end
