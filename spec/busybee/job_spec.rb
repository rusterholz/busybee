# frozen_string_literal: true

require "active_support/core_ext/numeric/time"

RSpec.describe Busybee::Job do
  it_behaves_like "a two-cardinality projection" do
    let(:projectable) do
      described_class.new(raw_job, client: client).tap do |job|
        job.timestamps.stamp!(:activated_at)
        job.set_context(source: :poll, buffered: true, worker_class: String, note: "scratch")
      end
    end
  end

  let(:client) { instance_double(Busybee::Client) }

  let(:raw_job) do
    # Using plain double since protobuf generates accessors dynamically.
    # Field names verified against proto/gateway.proto ActivatedJob message.
    # rubocop:disable RSpec/VerifiedDoubles
    double(
      "Busybee::GRPC::ActivatedJob",
      key: 123456,
      type: "find_available_driver",
      processInstanceKey: 789012,
      bpmnProcessId: "assign_delivery_driver",
      processDefinitionKey: 345678,
      elementId: "task-find-driver",
      elementInstanceKey: 901234,
      customHeaders: '{"priority":"high"}',
      worker: "worker-1",
      retries: 3,
      priority: 40,
      businessId: "",
      deadline: 1640000000000,
      variables: "{\"order\":{\"id\":\"550e8400-e29b-41d4-a716-446655440000\",\"amount\":99.99," \
                 "\"customerName\":\"Jane Doe\"},\"processTimeout\":\"PT1H\"}"
    )
    # rubocop:enable RSpec/VerifiedDoubles
  end

  let(:job) { described_class.new(raw_job, client: client) }

  describe "#initialize" do
    it "wraps a raw job protobuf" do
      expect(job).to be_a(described_class)
    end

    it "initializes with :ready status" do
      expect(job.status).to eq(:ready)
    end

    it "requires a client parameter" do
      expect { described_class.new(raw_job) }.to raise_error(ArgumentError)
    end
  end

  describe "#worker_name" do
    it "returns the process-wide worker identity (container, not the per-job worker)" do
      allow(Busybee).to receive(:worker_name).and_return("orders-pod-7")
      expect(job.worker_name).to eq("orders-pod-7")
    end
  end

  describe "#client" do
    it "returns the client instance" do
      expect(job.client).to be(client)
    end
  end

  describe "delegation to raw job" do
    it "delegates #key to raw job" do
      expect(job.key).to eq(123456)
    end

    it "delegates #type to raw job" do
      expect(job.type).to eq("find_available_driver")
    end

    it "delegates #job_type to raw job so hook filters resolve by domain name" do
      expect(job.job_type).to eq("find_available_driver")
    end

    it "delegates #process_instance_key to raw job" do
      expect(job.process_instance_key).to eq(789012)
    end

    it "delegates #bpmn_process_id to raw job" do
      expect(job.bpmn_process_id).to eq("assign_delivery_driver")
    end

    it "delegates #element_id to raw job" do
      expect(job.element_id).to eq("task-find-driver")
    end

    it "delegates #retries to raw job" do
      expect(job.retries).to eq(3)
    end

    it "returns deadline as a UTC Time object" do
      expect(job.deadline).to be_a(Time)
      expect(job.deadline).to eq(Time.at(1640000000))
      expect(job.deadline).to be_utc
    end

    it "freezes the deadline" do
      expect(job.deadline).to be_frozen
    end

    it "memoizes the deadline" do
      deadline1 = job.deadline
      deadline2 = job.deadline
      expect(deadline1.object_id).to eq(deadline2.object_id)
    end
  end

  describe "#variables" do
    it "parses JSON variables into HashWithIndifferentAccess" do
      vars = job.variables
      expect(vars).to be_a(ActiveSupport::HashWithIndifferentAccess)
      expect(vars[:processTimeout]).to eq("PT1H")
      expect(vars["processTimeout"]).to eq("PT1H")
    end

    it "supports nested hash access with indifferent access" do
      expect(job.variables[:order][:id]).to eq("550e8400-e29b-41d4-a716-446655440000")
      expect(job.variables["order"]["id"]).to eq("550e8400-e29b-41d4-a716-446655440000")
      expect(job.variables[:order]["amount"]).to eq(99.99)
      expect(job.variables["order"][:customerName]).to eq("Jane Doe")
    end

    it "supports method-style access with snake_case conversion" do
      expect(job.variables.process_timeout).to eq("PT1H")
      expect(job.variables.order.id).to eq("550e8400-e29b-41d4-a716-446655440000")
      expect(job.variables.order.amount).to eq(99.99)
      expect(job.variables.order.customer_name).to eq("Jane Doe")
    end

    it "chains HashAccess mixin recursively to nested hashes" do
      order = job.variables.order
      expect(order).to be_a(ActiveSupport::HashWithIndifferentAccess)
      expect(order).to respond_to(:customer_name)
      expect(order.customer_name).to eq("Jane Doe")
    end

    it "raises NoMethodError for non-existent keys via method access" do
      expect { job.variables.non_existent_key }.to raise_error(NoMethodError)
    end

    it "freezes the returned hash" do
      expect(job.variables).to be_frozen
    end

    it "recursively freezes nested hashes" do
      expect(job.variables[:order]).to be_frozen
    end

    it "prevents modification of variables" do
      expect { job.variables[:newKey] = "value" }.to raise_error(FrozenError)
    end

    it "prevents modification of nested variables" do
      expect { job.variables[:order][:newKey] = "value" }.to raise_error(FrozenError)
    end

    it "memoizes parsed variables" do
      vars1 = job.variables
      vars2 = job.variables
      expect(vars1.object_id).to eq(vars2.object_id)
    end

    context "when variables is nil" do
      let(:raw_job) do
        double( # rubocop:disable RSpec/VerifiedDoubles
          "Busybee::GRPC::ActivatedJob",
          key: 123456,
          type: "test",
          processInstanceKey: 789012,
          bpmnProcessId: "test-workflow",
          retries: 3,
          deadline: 1640000000000,
          customHeaders: "{}",
          variables: nil
        )
      end

      it "returns empty frozen hash" do
        vars = job.variables
        expect(vars).to eq({})
        expect(vars).to be_frozen
        expect(vars).to be_a(ActiveSupport::HashWithIndifferentAccess)
      end
    end

    context "when variables is empty string" do
      let(:raw_job) do
        double( # rubocop:disable RSpec/VerifiedDoubles
          "Busybee::GRPC::ActivatedJob",
          key: 123456,
          type: "test",
          processInstanceKey: 789012,
          bpmnProcessId: "test-workflow",
          retries: 3,
          deadline: 1640000000000,
          customHeaders: "{}",
          variables: ""
        )
      end

      it "returns empty frozen hash" do
        vars = job.variables
        expect(vars).to eq({})
        expect(vars).to be_frozen
        expect(vars).to be_a(ActiveSupport::HashWithIndifferentAccess)
      end
    end

    context "when variables JSON is invalid" do
      let(:raw_job) do
        double( # rubocop:disable RSpec/VerifiedDoubles
          "Busybee::GRPC::ActivatedJob",
          key: 123456,
          type: "test",
          processInstanceKey: 789012,
          bpmnProcessId: "test-workflow",
          retries: 3,
          deadline: 1640000000000,
          customHeaders: "{}",
          variables: "{invalid json"
        )
      end

      it "raises Busybee::InvalidJobJson" do
        expect { job.variables }.to raise_error(Busybee::InvalidJobJson, /failed to parse job variables/i)
      end

      it "wraps the original JSON::ParserError" do
        job.variables
      rescue Busybee::InvalidJobJson => e
        expect(e.cause).to be_a(JSON::ParserError)
      end
    end
  end

  describe "#headers" do
    it "parses JSON custom headers into HashWithIndifferentAccess" do
      headers = job.headers
      expect(headers).to be_a(ActiveSupport::HashWithIndifferentAccess)
      expect(headers[:priority]).to eq("high")
      expect(headers["priority"]).to eq("high")
    end

    it "supports method-style access with snake_case conversion" do
      # Add a header with camelCase to test conversion
      raw_job_with_camel = double( # rubocop:disable RSpec/VerifiedDoubles
        "Busybee::GRPC::ActivatedJob",
        key: 123456,
        type: "test",
        processInstanceKey: 789012,
        bpmnProcessId: "test-workflow",
        retries: 3,
        deadline: 1640000000000,
        variables: "{}",
        customHeaders: '{"maxRetries":5}'
      )
      test_job = described_class.new(raw_job_with_camel, client: client)
      expect(test_job.headers.max_retries).to eq(5)
    end

    it "freezes the returned hash" do
      expect(job.headers).to be_frozen
    end

    it "prevents modification of headers" do
      expect { job.headers[:newKey] = "value" }.to raise_error(FrozenError)
    end

    it "memoizes parsed headers" do
      headers1 = job.headers
      headers2 = job.headers
      expect(headers1.object_id).to eq(headers2.object_id)
    end

    context "when customHeaders is nil" do
      let(:raw_job) do
        double( # rubocop:disable RSpec/VerifiedDoubles
          "Busybee::GRPC::ActivatedJob",
          key: 123456,
          type: "test",
          processInstanceKey: 789012,
          bpmnProcessId: "test-workflow",
          retries: 3,
          deadline: 1640000000000,
          variables: "{}",
          customHeaders: nil
        )
      end

      it "returns empty frozen hash" do
        headers = job.headers
        expect(headers).to eq({})
        expect(headers).to be_frozen
        expect(headers).to be_a(ActiveSupport::HashWithIndifferentAccess)
      end
    end

    context "when customHeaders is empty string" do
      let(:raw_job) do
        double( # rubocop:disable RSpec/VerifiedDoubles
          "Busybee::GRPC::ActivatedJob",
          key: 123456,
          type: "test",
          processInstanceKey: 789012,
          bpmnProcessId: "test-workflow",
          retries: 3,
          deadline: 1640000000000,
          variables: "{}",
          customHeaders: ""
        )
      end

      it "returns empty frozen hash" do
        headers = job.headers
        expect(headers).to eq({})
        expect(headers).to be_frozen
        expect(headers).to be_a(ActiveSupport::HashWithIndifferentAccess)
      end
    end

    context "when customHeaders JSON is invalid" do
      let(:raw_job) do
        double( # rubocop:disable RSpec/VerifiedDoubles
          "Busybee::GRPC::ActivatedJob",
          key: 123456,
          type: "test",
          processInstanceKey: 789012,
          bpmnProcessId: "test-workflow",
          retries: 3,
          deadline: 1640000000000,
          variables: "{}",
          customHeaders: "{invalid json"
        )
      end

      it "raises Busybee::InvalidJobJson" do
        expect { job.headers }.to raise_error(Busybee::InvalidJobJson, /failed to parse job headers/i)
      end

      it "wraps the original JSON::ParserError" do
        job.headers
      rescue Busybee::InvalidJobJson => e
        expect(e.cause).to be_a(JSON::ParserError)
      end
    end
  end

  describe "status predicates" do
    describe "#ready?" do
      it "returns true when status is :ready" do
        expect(job).to be_ready
      end

      it "returns false when status is :complete" do
        job.send(:resolution).resolve_to(:complete)
        expect(job).not_to be_ready
      end

      it "returns false when status is :failed" do
        job.send(:resolution).resolve_to(:failed)
        expect(job).not_to be_ready
      end

      it "returns false when status is :error" do
        job.send(:resolution).resolve_to(:error)
        expect(job).not_to be_ready
      end
    end

    describe "#complete?" do
      it "returns false when status is :ready" do
        expect(job).not_to be_complete
      end

      it "returns true when status is :complete" do
        job.send(:resolution).resolve_to(:complete)
        expect(job).to be_complete
      end
    end

    describe "#failed?" do
      it "returns false when status is :ready" do
        expect(job).not_to be_failed
      end

      it "returns true when status is :failed" do
        job.send(:resolution).resolve_to(:failed)
        expect(job).to be_failed
      end
    end

    describe "#error?" do
      it "returns false when status is :ready" do
        expect(job).not_to be_error
      end

      it "returns true when status is :error" do
        job.send(:resolution).resolve_to(:error)
        expect(job).to be_error
      end
    end
  end

  describe "#complete!" do
    context "when job is ready" do
      it "calls client.complete_job with job key and variables" do
        allow(client).to receive(:complete_job)

        job.complete!(result: "success")

        expect(client).to have_received(:complete_job).with(123456, vars: { result: "success" })
      end

      it "defaults to empty hash when no variables provided" do
        allow(client).to receive(:complete_job)

        job.complete!

        expect(client).to have_received(:complete_job).with(123456, vars: {})
      end

      it "changes status to :complete" do
        allow(client).to receive(:complete_job)

        expect { job.complete! }.to change(job, :status).from(:ready).to(:complete)
      end

      it "returns truthy value" do
        allow(client).to receive(:complete_job).and_return(true)

        expect(job.complete!).to be_truthy
      end
    end

    context "when job is already complete" do
      before do
        allow(client).to receive(:complete_job)
        job.complete!
      end

      it "raises Busybee::JobAlreadyHandled" do
        expect { job.complete! }.to raise_error(
          Busybee::JobAlreadyHandled,
          /cannot complete job.*already complete/i
        )
      end
    end

    context "when job is already failed" do
      before do
        allow(client).to receive(:fail_job)
        job.fail!("Error")
      end

      it "raises Busybee::JobAlreadyHandled" do
        expect { job.complete! }.to raise_error(
          Busybee::JobAlreadyHandled,
          /cannot complete job.*already failed/i
        )
      end
    end

    context "when job is already in error state" do
      before do
        allow(client).to receive(:throw_bpmn_error)
        job.throw_bpmn_error!("ERROR_CODE")
      end

      it "raises Busybee::JobAlreadyHandled" do
        expect { job.complete! }.to raise_error(
          Busybee::JobAlreadyHandled,
          /cannot complete job.*already error/i
        )
      end
    end
  end

  describe "#fail!" do
    context "when job is ready" do
      it "calls client.fail_job with job key and error message" do
        allow(client).to receive(:fail_job)

        job.fail!("Something went wrong")

        expect(client).to have_received(:fail_job).with(
          123456,
          "Something went wrong",
          retries: 2,
          backoff: nil
        )
      end

      it "passes through optional retries parameter" do
        allow(client).to receive(:fail_job)

        job.fail!("Error", retries: 5)

        expect(client).to have_received(:fail_job).with(
          123456,
          "Error",
          retries: 5,
          backoff: nil
        )
      end

      it "decrements the activation retry count and reflects it in #retries afterward" do
        allow(client).to receive(:fail_job)

        job.fail!("Error") # activation retries: 3

        expect(client).to have_received(:fail_job).with(123456, "Error", retries: 2, backoff: nil)
        expect(job.retries).to eq(2) # #retries now returns what the engine believes
      end

      it "decrements from an update_retries override rather than the activation count" do
        allow(client).to receive_messages(update_job_retries: nil, fail_job: nil)
        job.update_retries(7)

        job.fail!("Error")

        expect(client).to have_received(:fail_job).with(123456, "Error", retries: 6, backoff: nil)
        expect(job.retries).to eq(6)
      end

      it "sends 0, never a negative count, for a job that arrived with no retries left" do
        wire = build_test_client
        last_chance = build_test_job(retries: 0, client: wire)

        last_chance.fail!("Error")

        expect(wire.received(:fail_job).map(&:retries)).to eq([0])
        expect(last_chance.retries).to eq(0)
      end

      it "passes through optional backoff parameter as integer" do
        allow(client).to receive(:fail_job)

        job.fail!("Error", backoff: 5000)

        expect(client).to have_received(:fail_job).with(
          123456,
          "Error",
          retries: 2,
          backoff: 5000
        )
      end

      it "passes through optional backoff parameter as Duration" do
        duration = 5.seconds
        allow(client).to receive(:fail_job)

        job.fail!("Error", backoff: duration)

        expect(client).to have_received(:fail_job).with(
          123456,
          "Error",
          retries: 2,
          backoff: duration
        )
      end

      it "changes status to :failed" do
        allow(client).to receive(:fail_job)

        expect { job.fail!("Error") }.to change(job, :status).from(:ready).to(:failed)
      end

      it "returns truthy value" do
        allow(client).to receive(:fail_job).and_return(true)

        expect(job.fail!("Error")).to be_truthy
      end

      it "captures the formatted error message to Resolution" do
        allow(client).to receive(:fail_job)

        job.fail!("Something went wrong")

        expect(job.send(:resolution).error_message).to eq("Something went wrong")
      end

      it "captures the exception to Resolution when passed an exception" do
        allow(client).to receive(:fail_job)
        err = StandardError.new("boom")

        job.fail!(err)

        expect(job.error).to be(err)
      end

      context "when passed an exception" do
        let(:error) { StandardError.new("Something broke") }

        it "formats message as [ExceptionClass] message" do
          allow(client).to receive(:fail_job)

          job.fail!(error)

          expect(client).to have_received(:fail_job).with(
            123456,
            "[StandardError] Something broke",
            retries: 2,
            backoff: nil
          )
        end

        context "when exception has a cause" do
          let(:error) do
            begin
              raise ArgumentError, "Invalid input"
            rescue ArgumentError
              raise StandardError, "Something broke"
            end
          rescue StandardError => e
            e
          end

          it "appends cause information" do
            allow(client).to receive(:fail_job)

            job.fail!(error)

            expect(client).to have_received(:fail_job).with(
              123456,
              "[StandardError] Something broke (caused by: [ArgumentError] Invalid input)",
              retries: 2,
              backoff: nil
            )
          end
        end
      end
    end

    context "when job is already complete" do
      before do
        allow(client).to receive(:complete_job)
        job.complete!
      end

      it "raises Busybee::JobAlreadyHandled" do
        expect { job.fail!("Error") }.to raise_error(
          Busybee::JobAlreadyHandled,
          /cannot fail job.*already complete/i
        )
      end
    end

    context "when job is already failed" do
      before do
        allow(client).to receive(:fail_job)
        job.fail!("Error")
      end

      it "raises Busybee::JobAlreadyHandled" do
        expect { job.fail!("Error") }.to raise_error(
          Busybee::JobAlreadyHandled,
          /cannot fail job.*already failed/i
        )
      end
    end

    context "when client.fail_job raises mid-call" do
      before { allow(client).to receive(:fail_job).and_raise(StandardError.new("grpc down")) }

      it "leaves the error captured on Resolution with status still :ready" do
        err = StandardError.new("original")

        expect { job.fail!(err) }.to raise_error(StandardError, "grpc down")

        expect(job.error).to be(err)
        expect(job.status).to eq(:ready)
      end
    end
  end

  describe "#throw_bpmn_error!" do
    context "when job is ready" do
      it "calls client.throw_bpmn_error with job key and error code string" do
        allow(client).to receive(:throw_bpmn_error)

        job.throw_bpmn_error!("ORDER_NOT_FOUND")

        expect(client).to have_received(:throw_bpmn_error).with(
          123456,
          "ORDER_NOT_FOUND",
          message: ""
        )
      end

      it "passes through optional message parameter" do
        allow(client).to receive(:throw_bpmn_error)

        job.throw_bpmn_error!("ORDER_NOT_FOUND", "Order 550e8400 not found in database")

        expect(client).to have_received(:throw_bpmn_error).with(
          123456,
          "ORDER_NOT_FOUND",
          message: "Order 550e8400 not found in database"
        )
      end

      it "converts snake_case symbol to UPPERCASE_SNAKE_CASE string" do
        allow(client).to receive(:throw_bpmn_error)

        job.throw_bpmn_error!(:order_not_found)

        expect(client).to have_received(:throw_bpmn_error).with(
          123456,
          "ORDER_NOT_FOUND",
          message: ""
        )
      end

      it "converts snake_case symbol with message" do
        allow(client).to receive(:throw_bpmn_error)

        job.throw_bpmn_error!(:payment_failed, "Insufficient funds")

        expect(client).to have_received(:throw_bpmn_error).with(
          123456,
          "PAYMENT_FAILED",
          message: "Insufficient funds"
        )
      end

      context "when passed an exception" do
        let(:error) { Class.new(StandardError).new("Order not found") }

        before do
          stub_const("OrderNotFoundError", error.class)
        end

        it "converts exception class name to error code" do
          allow(client).to receive(:throw_bpmn_error)

          job.throw_bpmn_error!(error)

          expect(client).to have_received(:throw_bpmn_error).with(
            123456,
            "ORDER_NOT_FOUND_ERROR",
            message: "Order not found"
          )
        end
      end

      context "when passed a namespaced exception" do
        let(:error) { Class.new(StandardError).new("Invalid state") }

        before do
          stub_const("MyApp::Domain::InvalidStateError", error.class)
        end

        it "converts fully-qualified exception class name to error code" do
          allow(client).to receive(:throw_bpmn_error)

          job.throw_bpmn_error!(error)

          expect(client).to have_received(:throw_bpmn_error).with(
            123456,
            "MY_APP_DOMAIN_INVALID_STATE_ERROR",
            message: "Invalid state"
          )
        end
      end

      it "changes status to :error" do
        allow(client).to receive(:throw_bpmn_error)

        expect { job.throw_bpmn_error!("ERROR_CODE") }.to change(job, :status).from(:ready).to(:error)
      end

      it "returns truthy value" do
        allow(client).to receive(:throw_bpmn_error).and_return(true)

        expect(job.throw_bpmn_error!("ERROR_CODE")).to be_truthy
      end

      it "captures error_code and error_message to Resolution" do
        allow(client).to receive(:throw_bpmn_error)

        job.throw_bpmn_error!(:order_not_found, "Order 550e8400 not found")

        expect(job.error_code).to eq("ORDER_NOT_FOUND")
        expect(job.send(:resolution).error_message).to eq("Order 550e8400 not found")
      end

      it "captures the exception to Resolution when given one" do
        stub_const("OrderNotFoundError", Class.new(StandardError))
        err = OrderNotFoundError.new("Order 550e8400 not found")
        allow(client).to receive(:throw_bpmn_error)

        job.throw_bpmn_error!(err)

        expect(job.error).to be(err)
        expect(job.error_code).to eq("ORDER_NOT_FOUND_ERROR")
        expect(job.send(:resolution).error_message).to eq("Order 550e8400 not found")
      end
    end

    context "when job is already complete" do
      before do
        allow(client).to receive(:complete_job)
        job.complete!
      end

      it "raises Busybee::JobAlreadyHandled" do
        expect { job.throw_bpmn_error!("ERROR_CODE") }.to raise_error(
          Busybee::JobAlreadyHandled,
          /cannot throw bpmn error.*already complete/i
        )
      end
    end

    context "when job is already failed" do
      before do
        allow(client).to receive(:fail_job)
        job.fail!("Error")
      end

      it "raises Busybee::JobAlreadyHandled" do
        expect { job.throw_bpmn_error!("ERROR_CODE") }.to raise_error(
          Busybee::JobAlreadyHandled,
          /cannot throw bpmn error.*already failed/i
        )
      end
    end

    context "when job is already in error state" do
      before do
        allow(client).to receive(:throw_bpmn_error)
        job.throw_bpmn_error!("ERROR_CODE")
      end

      it "raises Busybee::JobAlreadyHandled" do
        expect { job.throw_bpmn_error!("ERROR_CODE") }.to raise_error(
          Busybee::JobAlreadyHandled,
          /cannot throw bpmn error.*already error/i
        )
      end
    end

    context "when client.throw_bpmn_error raises mid-call" do
      before { allow(client).to receive(:throw_bpmn_error).and_raise(StandardError.new("grpc down")) }

      it "leaves the error data captured on Resolution with status still :ready" do
        expect { job.throw_bpmn_error!(:order_not_found, "missing") }.to raise_error(StandardError, "grpc down")

        expect(job.error_code).to eq("ORDER_NOT_FOUND")
        expect(job.send(:resolution).error_message).to eq("missing")
        expect(job.status).to eq(:ready)
      end
    end
  end

  describe "does not fire job lifecycle hooks" do
    # complete!/fail!/throw_bpmn_error! perform the gRPC call and update
    # the Resolution PORO. Hook firing (including after_perform) is a
    # Worker.perform_job concern — one ensure block, post-perform. These
    # methods invoke no hook callbacks themselves, so they also cannot
    # raise Busybee::Worker::Shutdown even with a shutdown_on-classed
    # after_perform hook registered.
    around { |example| isolate_busybee_hooks { example.run } }

    it "#complete! does not fire after_perform" do
      allow(client).to receive(:complete_job)
      invocations = 0
      Busybee.after_perform { invocations += 1 }

      job.complete!

      expect(invocations).to eq(0)
    end

    it "#fail! does not fire after_perform" do
      allow(client).to receive(:fail_job)
      invocations = 0
      Busybee.after_perform { invocations += 1 }

      job.fail!("boom")

      expect(invocations).to eq(0)
    end

    it "#throw_bpmn_error! does not fire after_perform" do
      allow(client).to receive(:throw_bpmn_error)
      invocations = 0
      Busybee.after_perform { invocations += 1 }

      job.throw_bpmn_error!(:some_code)

      expect(invocations).to eq(0)
    end
  end

  describe "call correlation" do
    # A job's own engine calls must carry the job whatever the thread — a
    # manual complete! from outside the perform window (an async worker's own
    # thread) would otherwise build an uncorrelated Call.
    it "seeds itself as the correlation job for the duration of complete!" do
      seen = :unset
      allow(client).to receive(:complete_job) { seen = Busybee::Client::Call.current_job }

      job.complete!

      expect(seen).to be(job)
      expect(Busybee::Client::Call.current_job).to be_nil
    end

    it "seeds itself during fail!, throw_bpmn_error!, and the update calls" do
      seen = {}
      %i[fail_job throw_bpmn_error update_job_retries update_job_timeout update_job_priority].each do |op|
        allow(client).to receive(op) { seen[op] = Busybee::Client::Call.current_job }
      end
      failer = described_class.new(raw_job, client: client)
      thrower = described_class.new(raw_job, client: client)

      failer.fail!("boom")
      thrower.throw_bpmn_error!("CODE")
      job.update_retries(5)
      job.update_timeout(30_000)
      job.update_priority(90)

      expect(seen).to eq(fail_job: failer, throw_bpmn_error: thrower,
                         update_job_retries: job, update_job_timeout: job, update_job_priority: job)
    end
  end

  describe "#update_retries" do
    it "calls client.update_job_retries with job key and count" do
      allow(client).to receive(:update_job_retries)

      job.update_retries(5)

      expect(client).to have_received(:update_job_retries).with(123456, 5)
    end

    it "updates the local retries value" do
      allow(client).to receive(:update_job_retries)

      expect { job.update_retries(5) }.to change(job, :retries).from(3).to(5)
    end

    it "does not change job status" do
      allow(client).to receive(:update_job_retries)

      expect { job.update_retries(5) }.not_to change(job, :status)
    end
  end

  describe "#update_timeout" do
    it "takes a numeric String, sending and keeping the same milliseconds" do
      wire = build_test_client
      extended = build_test_job(client: wire)
      now = Time.now.utc
      allow(Time).to receive(:now).and_return(now)

      extended.update_timeout("120000")

      expect(wire.received(:update_job_timeout).map(&:timeout)).to eq([120_000])
      expect(extended.deadline).to eq(now + 120)
    end

    it "refuses nil, leaving the lease and the deadline as they were" do
      wire = build_test_client
      extended = build_test_job(client: wire)

      deadline = extended.deadline

      expect { extended.update_timeout(nil) }.to raise_error(ArgumentError, /job_timeout/)
      expect(wire.received(:update_job_timeout)).to be_empty
      expect(extended.deadline).to eq(deadline)
    end

    it "calls client.update_job_timeout with job key and duration" do
      allow(client).to receive(:update_job_timeout)

      job.update_timeout(30_000)

      expect(client).to have_received(:update_job_timeout).with(123456, 30_000)
    end

    it "passes through Duration objects" do
      duration = 30.seconds
      allow(client).to receive(:update_job_timeout)

      job.update_timeout(duration)

      expect(client).to have_received(:update_job_timeout).with(123456, duration)
    end

    it "updates the local deadline from integer milliseconds" do
      allow(client).to receive(:update_job_timeout)
      freeze_time = Time.now.utc

      allow(Time).to receive(:now).and_return(freeze_time)
      job.update_timeout(30_000)

      expect(job.deadline).to eq(freeze_time + 30)
      expect(job.deadline).to be_utc
      expect(job.deadline).to be_frozen
    end

    it "updates the local deadline from Duration" do
      allow(client).to receive(:update_job_timeout)
      freeze_time = Time.now.utc

      allow(Time).to receive(:now).and_return(freeze_time)
      job.update_timeout(30.seconds)

      expect(job.deadline).to eq(freeze_time + 30)
    end

    it "does not change job status" do
      allow(client).to receive(:update_job_timeout)

      expect { job.update_timeout(30_000) }.not_to change(job, :status)
    end
  end

  describe "#priority" do
    it "reads the priority the job was activated with" do
      expect(job.priority).to eq(40)
    end
  end

  describe "#update_priority" do
    it "calls client.update_job_priority with job key and priority" do
      allow(client).to receive(:update_job_priority)

      job.update_priority(90)

      expect(client).to have_received(:update_job_priority).with(123456, 90)
    end

    it "updates the local priority value" do
      allow(client).to receive(:update_job_priority)

      expect { job.update_priority(90) }.to change(job, :priority).from(40).to(90)
    end

    it "keeps the activation-time priority when the update fails" do
      allow(client).to receive(:update_job_priority).and_raise(Busybee::GRPC::Error.wrap(GRPC::Unimplemented.new))

      expect { job.update_priority(90) }.to raise_error(Busybee::GRPC::Error)
      expect(job.priority).to eq(40)
    end

    it "does not change job status" do
      allow(client).to receive(:update_job_priority)

      expect { job.update_priority(90) }.not_to change(job, :status)
    end
  end

  describe "#process_instance_business_id" do
    it "is nil when the job arrived without one" do
      expect(job.process_instance_business_id).to be_nil
    end

    it "reads the business ID the job arrived with" do
      allow(raw_job).to receive(:businessId).and_return("ORD-1")

      expect(job.process_instance_business_id).to eq("ORD-1")
    end

    it "reads a staged business ID" do
      job.process_instance_business_id = "ORD-2"

      expect(job.process_instance_business_id).to eq("ORD-2")
    end
  end

  describe "#process_instance_business_id=" do
    before { allow(client).to receive(:complete_job) }

    it "sends the staged business ID with complete!" do
      job.process_instance_business_id = "ORD-2"
      job.complete!(done: true)

      expect(client).to have_received(:complete_job).with(123456, vars: { done: true }, business_id: "ORD-2")
    end

    it "stages a symbol as a string" do
      job.process_instance_business_id = :"ORD-2"

      expect(job.process_instance_business_id).to eq("ORD-2")
    end

    it "sends no business ID when none is staged" do
      job.complete!

      expect(client).to have_received(:complete_job).with(123456, vars: {})
    end

    it "clears a staged business ID with nil" do
      job.process_instance_business_id = "ORD-2"
      job.process_instance_business_id = nil
      job.complete!

      expect(job.process_instance_business_id).to be_nil
      expect(client).to have_received(:complete_job).with(123456, vars: {})
    end

    it "supports the ||= idiom without raising on a job that arrived with one" do
      allow(raw_job).to receive(:businessId).and_return("ORD-1")

      job.process_instance_business_id ||= "ORD-2"
      job.complete!

      expect(job.process_instance_business_id).to eq("ORD-1")
      expect(client).to have_received(:complete_job).with(123456, vars: {})
    end

    it "discards the staged business ID when the job fails" do
      allow(client).to receive(:fail_job)
      job.process_instance_business_id = "ORD-2"
      job.fail!("boom")

      expect(job.process_instance_business_id).to be_nil
    end

    it "discards the staged business ID when the job throws a BPMN error" do
      allow(client).to receive(:throw_bpmn_error)
      job.process_instance_business_id = "ORD-2"
      job.throw_bpmn_error!("CODE")

      expect(job.process_instance_business_id).to be_nil
    end

    it "keeps the staged business ID when the completion is rejected, for the next attempt" do
      allow(client).to receive(:complete_job).and_raise(Busybee::GRPC::Error.wrap(GRPC::FailedPrecondition.new))
      job.process_instance_business_id = "ORD-2"

      expect { job.complete! }.to raise_error(Busybee::GRPC::Error)
      expect(job.process_instance_business_id).to eq("ORD-2")
    end

    it "accepts 256 characters, counted as Zeebe counts them" do
      expect { job.process_instance_business_id = "x" * 256 }.not_to raise_error
      expect { job.process_instance_business_id = "😀" * 128 }.not_to raise_error
    end

    it "raises ArgumentError for an empty business ID" do
      expect { job.process_instance_business_id = "" }.to raise_error(ArgumentError, /business ID can't be empty/)
    end

    it "raises ArgumentError past 256 characters, counted as Zeebe counts them" do
      expect { job.process_instance_business_id = "x" * 257 }.
        to raise_error(ArgumentError, "business ID is longer than 256 UTF-16 code units")
      expect { job.process_instance_business_id = "😀" * 129 }.
        to raise_error(ArgumentError, "business ID is longer than 256 UTF-16 code units")
    end

    context "when the job arrived with a business ID" do
      before { allow(raw_job).to receive(:businessId).and_return("ORD-1") }

      it "raises BusinessIdAlreadyAssigned for any value, nil and the same ID included" do
        ["ORD-2", "ORD-1", nil].each do |value|
          expect { job.process_instance_business_id = value }.to raise_error(
            Busybee::BusinessIdAlreadyAssigned,
            "Cannot assign a business ID to process instance 789012, it already has \"ORD-1\""
          )
        end
        expect(job.process_instance_business_id).to eq("ORD-1")
      end
    end

    context "when a business ID is already staged" do
      before { job.process_instance_business_id = "ORD-2" }

      it "takes the later value and logs a warning" do
        lines = capture_busybee_log { job.process_instance_business_id = "ORD-3" }

        expect(job.process_instance_business_id).to eq("ORD-3")
        expect(lines).to eq(["WARN [busybee] Replacing staged business ID \"ORD-2\" with \"ORD-3\" " \
                             "on find_available_driver job #123456"])
      end

      it "stays quiet when the same value is staged again, or the staged one is cleared" do
        lines = capture_busybee_log do
          job.process_instance_business_id = "ORD-2"
          job.process_instance_business_id = nil
        end

        expect(lines).to be_empty
      end
    end

    context "when the job is already resolved" do
      it "raises JobAlreadyHandled" do
        job.complete!

        expect { job.process_instance_business_id = "ORD-2" }.to raise_error(
          Busybee::JobAlreadyHandled, "Cannot assign a business ID through job 123456 because it is already complete"
        )
      end
    end
  end

  describe "#_record_result / #_record_error" do
    it "records a Hash result as a frozen HashWithIndifferentAccess" do
      job._record_result({ order_id: 123 })

      expect(job.result).to be_a(ActiveSupport::HashWithIndifferentAccess)
      expect(job.result).to be_frozen
      expect(job.result[:order_id]).to eq(123)
      expect(job.result["order_id"]).to eq(123)
    end

    it "keeps the first recorded result" do
      job._record_result({ first: true })
      job._record_result({ second: true })

      expect(job.result).to eq("first" => true)
    end

    it "ignores a non-Hash result, leaving the axis open" do
      job._record_result("not a hash")
      job._record_result(nil)
      expect(job.result).to be_nil

      job._record_result({ later: true })
      expect(job.result).to eq("later" => true)
    end

    it "records an error, keeping the first" do
      first = RuntimeError.new("first")
      job._record_error(first)
      job._record_error(RuntimeError.new("second"))

      expect(job.error).to be(first)
      expect(job.error_message).to eq("first")
    end

    it "records both axes independently, without resolving the job" do
      job._record_error(RuntimeError.new("boom"))
      job._record_result({ partial: true })

      expect(job.error_message).to eq("boom")
      expect(job.result).to eq("partial" => true)
      expect(job).to be_ready
    end
  end

  describe "timestamps" do
    describe "#stamp!" do
      it "sets both monotonic and UTC timestamps" do
        job.timestamps.stamp!(:activated_at)

        expect(job.activated_at(:monotonic)).to be_a(Float)
        expect(job.activated_at).to be_a(Time)
        expect(job.activated_at).to be_utc
      end

      it "returns self for chaining" do
        expect(job.timestamps.stamp!(:activated_at)).to be(job.timestamps)
      end

      it "uses monotonic clock for the base timestamp" do
        before = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        job.timestamps.stamp!(:activated_at)
        after = Process.clock_gettime(Process::CLOCK_MONOTONIC)

        expect(job.activated_at(:monotonic)).to be_between(before, after)
      end

      it "captures UTC wall clock for the utc timestamp" do
        before = Time.now.utc
        job.timestamps.stamp!(:activated_at)
        after = Time.now.utc

        expect(job.activated_at).to be_between(before, after)
      end

      it "accepts undeclared names (the timing primitive is name-agnostic)" do
        expect { job.timestamps.stamp!(:bogus_at) }.not_to raise_error
      end
    end

    describe "timestamp accessors" do
      it "returns nil before stamping" do
        %i[activated_at execution_started_at perform_started_at
           perform_finished_at resolved_at executed_at].each do |name|
          expect(job.public_send(name)).to be_nil, "expected #{name} to be nil"
          expect(job.public_send(name, :monotonic)).to be_nil, "expected #{name}(:monotonic) to be nil"
        end
      end

      it "supports all six timestamp pairs" do
        %i[activated_at execution_started_at perform_started_at
           perform_finished_at resolved_at executed_at].each do |name|
          job.timestamps.stamp!(name)
          expect(job.public_send(name, :monotonic)).to be_a(Float), "expected #{name}(:monotonic) to be Float"
          expect(job.public_send(name)).to be_a(Time), "expected #{name} to be Time"
        end
      end
    end
  end

  describe "predicate aliases (Phase 2 hook surface)" do
    it "exposes completed? as an alias for complete?" do
      job.send(:resolution).resolve_to(:complete)
      expect(job).to be_completed
    end

    it "exposes errored? as an alias for error?" do
      job.send(:resolution).resolve_to(:error)
      expect(job).to be_errored
    end
  end

  describe "#error_message" do
    it "returns the explicit error_message when set" do
      job.send(:resolution).resolve_to(:failed)
      job.send(:resolution).set_error(error_message: "explicit")
      expect(job.error_message).to eq("explicit")
    end

    it "falls back to error.message when error_message is unset" do
      job.send(:resolution).resolve_to(:failed)
      job.send(:resolution).set_error(RuntimeError.new("from-error"))
      expect(job.error_message).to eq("from-error")
    end

    it "is nil when both are unset" do
      expect(job.error_message).to be_nil
    end
  end

  describe "computed durations" do
    {
      perform_duration_ms: %i[perform_started_at perform_finished_at],
      resolution_duration_ms: %i[execution_started_at resolved_at],
      execution_duration_ms: %i[execution_started_at executed_at],
      buffer_latency_ms: %i[activated_at execution_started_at],
      total_duration_ms: %i[activated_at resolved_at],
      post_resolution_ms: %i[resolved_at executed_at],
      setup_duration_ms: %i[execution_started_at perform_started_at]
    }.each do |duration_method, (from, to)|
      describe "##{duration_method}" do
        it "is a positive Float when both #{from} and #{to} are stamped" do
          job.timestamps.stamp!(from)
          sleep 0.001
          job.timestamps.stamp!(to)

          expect(job.public_send(duration_method)).to be_a(Float)
          expect(job.public_send(duration_method)).to be > 0
        end

        it "is nil when #{from} is missing" do
          job.timestamps.stamp!(to)
          expect(job.public_send(duration_method)).to be_nil
        end

        it "is nil when #{to} is missing" do
          job.timestamps.stamp!(from)
          expect(job.public_send(duration_method)).to be_nil
        end
      end
    end
  end

  describe "#set_context" do
    it "routes activation-owned keys into Activation" do
      worker_class = stub_const("RouteWorker", Class.new)
      job.set_context(source: :poll, worker: worker_class.allocate)

      expect(job.source).to eq(:poll)
      expect(job.worker_class).to eq(worker_class)
    end

    it "lands non-owned keys in Context as scratch" do
      job.set_context(span: "trace-span", correlation_id: "abc")

      expect(job.context[:span]).to eq("trace-span")
      expect(job.context[:correlation_id]).to eq("abc")
    end

    it "returns self for chaining" do
      expect(job.set_context(foo: 1)).to be(job)
    end

    context "with Resolution-owned keys (the reservation list)" do
      Busybee::Job::Resolution::OWNED_KEYS.each do |key|
        it "drops :#{key} from Context and Resolution (it has a dedicated lifecycle method)" do
          capture_busybee_log { job.set_context(key => :sentinel, foo: 1) }

          aggregate_failures do
            expect(job.context[key]).to be_nil
            expect(job.context[:foo]).to eq(1)
            expect(job.status).to eq(:ready)
            expect(job.result).to be_nil
            expect(job.error).to be_nil
            expect(job.send(:resolution).error_code).to be_nil
            expect(job.send(:resolution).error_message).to be_nil
          end
        end

        it "logs a warning naming :#{key}, the job, and the lifecycle methods" do
          lines = capture_busybee_log { job.set_context(key => :sentinel) }

          expect(lines).to eq(["WARN [busybee] Dropping :#{key} passed to Job#set_context on find_available_driver " \
                               "job #123456; use complete!, fail! or throw_bpmn_error! for outcome data"])
        end
      end

      it "warns once per reserved key passed in a single call" do
        lines = capture_busybee_log { job.set_context(status: :complete, result: { x: 1 }, error_code: "X", foo: 1) }

        expect(lines.map { |line| line[/:\w+ passed/] }).
          to eq([":status passed", ":result passed", ":error_code passed"])
        expect(job.context[:foo]).to eq(1)
      end

      it "carries the job in JSON" do
        lines = capture_busybee_log(format: :json) { job.set_context(status: :complete) }

        expect(lines.first).to include("job_key" => 123_456, "job_type" => "find_available_driver", "level" => "warn")
      end
    end
  end

  describe "#context_tags" do
    it "merges raw payload + activation + resolution + timestamps + context tags" do
      worker_class = stub_const("AggWorker", Class.new)
      job.set_context(source: :poll, worker: worker_class.allocate)
      job.send(:resolution).resolve_to(:complete)
      job.context[:user_tier] = "premium" # context_tags drops this

      expect(job.context_tags).to include(
        job_type: job.type,
        bpmn_process_id: job.bpmn_process_id,
        source: :poll,
        worker_class: "AggWorker",
        status: :complete
      )
      expect(job.context_tags).not_to have_key(:user_tier)
    end

    it "leaves out the unbounded priority and business ID" do
      allow(raw_job).to receive(:businessId).and_return("ORD-1")

      expect(job.context_tags.keys).not_to include(:priority, :process_instance_business_id)
    end

    it "names the job's error by its class, as a label" do
      job._record_error(IOError.new("closed stream"))

      expect(job.context_tags).to include(error_class: "IOError")
    end

    it "leaves out an error class when the error carries no exception" do
      job._record_error(error_message: "out of stock")

      expect(job.context_tags).not_to have_key(:error_class)
    end

    it "leaves out retries, which changes within one job's life" do
      allow(client).to receive(:update_job_retries)
      job.update_retries(5)

      expect(job.context_tags).not_to have_key(:retries)
      expect(job.logging_context[:retries]).to eq(5) # the override, not the activation-time value
    end
  end

  describe "#error_class" do
    it "is the recorded exception's Class" do
      job._record_error(IOError.new("closed stream"))

      expect(job.error_class).to eq(IOError)
    end

    it "is nil with no exception recorded" do
      job._record_error(error_message: "out of stock")

      expect(job.error_class).to be_nil
    end
  end

  # Each resolution says so once the engine has taken it, through a real client.
  describe "resolution log lines" do
    let(:resolvable) { build_test_job(type: "ship_order", key: 7, retries: 3) }

    it "logs a completion" do
      expect(capture_busybee_log { resolvable.complete! }).to eq(["INFO [busybee] Completed ship_order job #7"])
    end

    it "logs a failure with its retries left and the exception" do
      lines = capture_busybee_log { resolvable.fail!(IOError.new("closed stream")) }

      expect(lines).to eq(["INFO [busybee] Failed ship_order job #7, 2 retries left (IOError: closed stream)"])
    end

    it "logs a failure with its retries left and the message" do
      lines = capture_busybee_log { resolvable.fail!("out of stock", retries: 0) }

      expect(lines).to eq(["INFO [busybee] Failed ship_order job #7, 0 retries left: out of stock"])
    end

    it "logs a failure with its last retry left in the singular" do
      lines = capture_busybee_log { resolvable.fail!("out of stock", retries: 1) }

      expect(lines).to eq(["INFO [busybee] Failed ship_order job #7, 1 retry left: out of stock"])
    end

    it "logs a BPMN error with its code and message" do
      lines = capture_busybee_log { resolvable.throw_bpmn_error!(:out_of_stock, "none left") }

      expect(lines).to eq(["INFO [busybee] Threw BPMN error OUT_OF_STOCK on ship_order job #7: none left"])
    end

    it "logs a BPMN error with no message by its code alone" do
      lines = capture_busybee_log { resolvable.throw_bpmn_error!(:out_of_stock) }

      expect(lines).to eq(["INFO [busybee] Threw BPMN error OUT_OF_STOCK on ship_order job #7"])
    end

    it "logs nothing when the engine refuses the resolution" do
      refused = build_test_job(key: 8, client: build_test_client.on(:complete_job) { raise GRPC::Unavailable, "gone" })

      lines = capture_busybee_log { expect { refused.complete! }.to raise_error(Busybee::GRPC::Error) }

      expect(lines).to be_empty
    end
  end

  describe "#logging_context" do
    it "is a strict superset of context_tags" do
      job.set_context(source: :stream, buffered: true)
      job.send(:resolution).resolve_to(:complete)
      job.context[:correlation_id] = "abc-123"
      job.context[:span] = Object.new # logging_context drops this

      tags = job.context_tags
      logging = job.logging_context

      tags.each do |key, value|
        expect(logging[key]).to eq(value), "expected logging_context[#{key.inspect}] to mirror context_tags"
      end
      expect(logging[:job_key]).to eq(job.key) # high-card, logging-only
      expect(logging[:correlation_id]).to eq("abc-123") # primitive scratch
      expect(logging).not_to have_key(:span) # complex object dropped
    end

    it "names the container the job ran in, as a worker's lines do, but never as a tag" do
      expect(job.logging_context[:worker_name]).to eq(Busybee.worker_name).and(be_present)
      expect(job.context_tags).not_to have_key(:worker_name)
    end

    # perform's result is workflow-instance data, so it never reaches a log.
    it "leaves out perform's result" do
      job._record_result(customer_email: "someone@example.com")

      expect(job.logging_context).not_to have_key(:result)
    end

    it "names the job's error by class and message, never the exception itself" do
      job._record_error(IOError.new("closed stream"))

      expect(job.logging_context).to include(error_class: "IOError", error_message: "closed stream").
        and(satisfy { |logging| !logging.key?(:error) })
    end

    it "reflects the update_timeout override in deadline" do
      allow(client).to receive(:update_job_timeout)
      original = job.logging_context[:deadline]
      job.update_timeout(60_000)

      expect(job.logging_context[:deadline]).to eq(job.deadline)
      expect(job.logging_context[:deadline]).not_to eq(original)
    end

    it "carries the priority the job arrived with" do
      expect(job.logging_context[:priority]).to eq(40)
    end

    it "keeps a priority of zero" do
      allow(raw_job).to receive(:priority).and_return(0)

      expect(job.logging_context).to include(priority: 0)
    end

    it "reflects the update_priority override in priority" do
      allow(client).to receive(:update_job_priority)
      job.update_priority(90)

      expect(job.logging_context[:priority]).to eq(90)
    end

    it "carries the business ID the job arrived with" do
      allow(raw_job).to receive(:businessId).and_return("ORD-1")

      expect(job.logging_context[:process_instance_business_id]).to eq("ORD-1")
    end

    it "carries a staged business ID" do
      job.process_instance_business_id = "ORD-2"

      expect(job.logging_context[:process_instance_business_id]).to eq("ORD-2")
    end

    it "omits the business ID when there is none" do
      expect(job.logging_context).not_to have_key(:process_instance_business_id)
    end
  end
end
