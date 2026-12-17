# frozen_string_literal: true

RSpec.describe Busybee::Client, "#throw_bpmn_error" do
  # look-up-order carries an error boundary event catching ORDER_NOT_FOUND, which leads to handle-missing-order.
  let(:error_boundary_bpmn_path) { File.expand_path("../../fixtures/error_boundary_process.bpmn", __dir__) }

  shared_examples "throw_bpmn_error" do
    around do |example|
      if example.metadata[:skip_process_instance]
        example.run
      else
        client.deploy_process(error_boundary_bpmn_path)

        with_process_instance("error-boundary-process") do
          example.run
        end
      end
    end

    it "throws a BPMN error the process catches" do
      job = activate_job("look-up-order")
      expect(job.process_instance_key).to eq(process_instance_key)

      expect(client.throw_bpmn_error(job.key, "ORDER_NOT_FOUND")).to be_truthy

      activate_job("handle-missing-order").mark_completed
      assert_process_completed!
    end

    it "throws a BPMN error with a message, caught the same way" do
      job = activate_job("look-up-order")

      expect(client.throw_bpmn_error(job.key, "ORDER_NOT_FOUND", message: "No order 42")).to be_truthy

      expect(activate_job("handle-missing-order").process_instance_key).to eq(process_instance_key)
    end

    it "raises error when job key does not exist", :skip_process_instance do
      non_existent_key = 999_999_999_999

      expect { client.throw_bpmn_error(non_existent_key, "ERROR_CODE") }.
        to raise_error(Busybee::GRPC::Error) do |error|
          expect(error.cause).to be_a(GRPC::NotFound)
          expect(error.grpc_status).to eq(:not_found)
        end
    end

    it "raises error when trying to throw error on already completed job" do
      job = activate_job("look-up-order")
      client.complete_job(job.key)

      expect { client.throw_bpmn_error(job.key, "ORDER_NOT_FOUND") }.
        to raise_error(Busybee::GRPC::Error) do |error|
          expect(error.cause).to be_a(GRPC::NotFound)
        end
    end
  end

  context "with local Zeebe", :integration do
    around do |example|
      original = Busybee.credential_type
      Busybee.credential_type = :insecure
      example.run
      Busybee.credential_type = original
    end

    let(:client) { local_busybee_client }

    it_behaves_like "throw_bpmn_error"

    it "raises an incident for an error code the process doesn't catch" do
      client.deploy_process(error_boundary_bpmn_path)
      with_process_instance("error-boundary-process") do
        job = activate_job("look-up-order")

        client.throw_bpmn_error(job.key, "PAYMENT_FAILED", message: "Insufficient funds")

        expect(incidents_for(process_instance_key)).to contain_exactly(
          include("errorType" => "UNHANDLED_ERROR_EVENT", "errorMessage" => include("PAYMENT_FAILED"))
        )
      end
    end
  end

  context "with Camunda Cloud", :camunda_cloud do
    around do |example|
      original = Busybee.credential_type
      Busybee.credential_type = :camunda_cloud
      example.run
      Busybee.credential_type = original
    end

    let(:client) { camunda_cloud_busybee_client }

    it_behaves_like "throw_bpmn_error"
  end
end
