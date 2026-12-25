# frozen_string_literal: true

require "active_support/core_ext/numeric/time"

require "busybee/testing/helpers"

RSpec.describe Busybee::Testing::Helpers do
  let(:test_class) do
    Class.new do
      include Busybee::Testing::Helpers
    end
  end
  let(:helper) { test_class.new }
  let(:mock_client) { instance_double(Busybee::GRPC::Gateway::Stub) }
  let(:bpmn_path) { File.expand_path("../../fixtures/simple_process.bpmn", __dir__) }
  let(:bpmn_content) { File.read(bpmn_path) }

  before do
    allow(described_class).to receive(:grpc_client).and_return(mock_client)
  end

  describe "#deploy_process" do
    let(:process_metadata) do
      double("ProcessMetadata", processDefinitionKey: 123, bpmnProcessId: "simple-process") # rubocop:disable RSpec/VerifiedDoubles
    end
    let(:deploy_response) do
      double( # rubocop:disable RSpec/VerifiedDoubles
        "DeployResponse",
        deployments: [
          double("Deployment", process: process_metadata) # rubocop:disable RSpec/VerifiedDoubles
        ]
      )
    end

    before do
      allow(mock_client).to receive(:deploy_resource).and_return(deploy_response)
    end

    it "refuses a path not named as BPMN, sending nothing" do
      expect { helper.deploy_process("rules.dmn") }.
        to raise_error(ArgumentError, "deploy_process deploys BPMN files only (.bpmn or .xml): rules.dmn")
      expect(mock_client).not_to have_received(:deploy_resource)
    end

    context "when deploying as-is (default)" do
      it "deploys the BPMN file without modification" do
        expect(mock_client).to receive(:deploy_resource) do |request| # rubocop:disable RSpec/MessageSpies
          expect(request).to be_an_instance_of(Busybee::GRPC::DeployResourceRequest)
          expect(request.resources.first.content).to eq(bpmn_content)
          deploy_response
        end
        helper.deploy_process(bpmn_path)
      end

      it "returns deployment info with original process_id" do
        result = helper.deploy_process(bpmn_path)
        expect(result[:process]).not_to be_nil
        expect(result[:process_id]).to eq("simple-process")
      end
    end

    context "when uniquify: true" do
      it "generates a unique process_id" do
        result = helper.deploy_process(bpmn_path, uniquify: true)
        expect(result[:process_id]).to match(/^test-process-[a-f0-9]{12}$/)
        expect(result[:process]).not_to be_nil
      end

      it "modifies BPMN content with unique ID" do
        expect(mock_client).to receive(:deploy_resource) do |request| # rubocop:disable RSpec/MessageSpies
          content = request.resources.first.content
          expect(content).not_to eq(bpmn_content)
          expect(content).to match(/<bpmn:process id="test-process-[a-f0-9]{12}"/)
          deploy_response
        end
        helper.deploy_process(bpmn_path, uniquify: true)
      end
    end

    context "when uniquify: custom-id" do
      it "uses the provided process_id" do
        result = helper.deploy_process(bpmn_path, uniquify: "my-custom-id")
        expect(result[:process_id]).to eq("my-custom-id")
        expect(result[:process]).not_to be_nil
      end

      it "modifies BPMN content with custom ID" do
        expect(mock_client).to receive(:deploy_resource) do |request| # rubocop:disable RSpec/MessageSpies
          content = request.resources.first.content
          expect(content).not_to eq(bpmn_content)
          expect(content).to include('<bpmn:process id="my-custom-id"')
          deploy_response
        end
        helper.deploy_process(bpmn_path, uniquify: "my-custom-id")
      end
    end

    context "with text outside ASCII" do
      let(:non_ascii_path) { File.expand_path("../../fixtures/non_ascii_process.bpmn", __dir__) }
      let(:non_ascii_id_path) { File.expand_path("../../fixtures/non_ascii_id_process.bpmn", __dir__) }

      # [the deployed content, deploy_process's result]
      def deploy(path, **)
        content = nil
        allow(mock_client).to receive(:deploy_resource) do |request|
          content = request.resources.first.content
          deploy_response
        end
        result = helper.deploy_process(path, **)
        [content, result]
      end

      it "deploys the file's bytes as they are" do
        expect(deploy(non_ascii_path).first).to eq(File.binread(non_ascii_path))
      end

      it "keeps those bytes when it uniquifies the process id" do
        content, = deploy(non_ascii_path, uniquify: "my-custom-id")
        expect(content).to include('<bpmn:process id="my-custom-id" name="Bestellung prüfen"'.b)
        expect(content).to include("„Bestellung“ – mit “Anführungszeichen”".b)
      end

      it "returns the file's own process id as a String equal to its literal" do
        expect(deploy(non_ascii_id_path).last[:process_id]).to eq("bestellung-prüfen")
      end

      it "uniquifies to an id outside ASCII, in a file with or without such text" do
        [non_ascii_path, bpmn_path].each do |path|
          content, result = deploy(path, uniquify: "prüfen-u")
          expect(result[:process_id]).to eq("prüfen-u")
          expect(content.scan('="prüfen-u"'.b).size).to eq(2) # the process and its diagram plane
        end
      end

      it "uniquifies to an id with a backslash as written" do
        content, = deploy(bpmn_path, uniquify: 'back\\0slash')
        expect(content).to include('<bpmn:process id="back\\0slash"')
      end
    end
  end

  describe "#with_process_instance" do
    let(:create_response) do
      double("CreateResponse", processInstanceKey: 98_765) # rubocop:disable RSpec/VerifiedDoubles
    end

    before do
      allow(mock_client).to receive(:create_process_instance).and_return(create_response)
      allow(mock_client).to receive(:cancel_process_instance)
    end

    it "creates a process instance and yields the key" do
      expect(mock_client).to receive(:create_process_instance) # rubocop:disable RSpec/MessageSpies

      yielded_key = nil
      helper.with_process_instance("my-process") do |key|
        yielded_key = key
      end

      expect(yielded_key).to eq(98_765)
    end

    it "passes variables to the process instance" do
      expect(mock_client).to receive(:create_process_instance) do |request| # rubocop:disable RSpec/MessageSpies
        expect(JSON.parse(request.variables)).to eq("foo" => "bar")
        create_response
      end

      helper.with_process_instance("my-process", foo: "bar") { |_| } # rubocop:disable Lint/EmptyBlock
    end

    it "cancels the process instance after the block" do
      expect(mock_client).to receive(:cancel_process_instance).with( # rubocop:disable RSpec/MessageSpies
        an_instance_of(Busybee::GRPC::CancelProcessInstanceRequest)
      )

      helper.with_process_instance("my-process") { |_| } # rubocop:disable Lint/EmptyBlock
    end

    it "cancels even if block raises" do
      expect(mock_client).to receive(:cancel_process_instance) # rubocop:disable RSpec/MessageSpies

      expect do
        helper.with_process_instance("my-process") { raise "oops" }
      end.to raise_error("oops")
    end

    it "ignores NotFound when canceling completed process" do
      allow(mock_client).to receive(:cancel_process_instance).and_raise(GRPC::NotFound)

      expect do
        helper.with_process_instance("my-process") { |_| } # rubocop:disable Lint/EmptyBlock
      end.not_to raise_error
    end
  end

  describe "#process_instance_key" do
    let(:create_response) { double("CreateResponse", processInstanceKey: 11_111) } # rubocop:disable RSpec/VerifiedDoubles

    before do
      allow(mock_client).to receive(:create_process_instance).and_return(create_response)
      allow(mock_client).to receive(:cancel_process_instance)
    end

    it "returns the current process instance key inside the block" do
      helper.with_process_instance("my-process") do |_|
        expect(helper.process_instance_key).to eq(11_111)
      end
    end
  end

  describe "#activate_job" do
    # Using plain doubles for protobuf response classes since they're dynamically generated
    # rubocop:disable RSpec/VerifiedDoubles
    let(:raw_job) do
      double(
        "Busybee::GRPC::ActivatedJob",
        key: 555,
        processInstanceKey: 98_765,
        variables: "{}",
        customHeaders: "{}",
        retries: 3
      )
    end
    let(:activate_response) { double("Busybee::GRPC::ActivateJobsResponse", jobs: [raw_job]) }
    # rubocop:enable RSpec/VerifiedDoubles

    before do
      allow(mock_client).to receive(:activate_jobs).and_return([activate_response])
    end

    it "returns an ActivatedJob" do
      result = helper.activate_job("my-task")
      expect(result).to be_a(Busybee::Testing::ActivatedJob)
      expect(result.key).to eq(555)
    end

    it "raises when no job is found" do
      empty_response = double("Busybee::GRPC::ActivateJobsResponse", jobs: []) # rubocop:disable RSpec/VerifiedDoubles
      allow(mock_client).to receive(:activate_jobs).and_return([empty_response])

      expect do
        helper.activate_job("missing-task")
      end.to raise_error(Busybee::Testing::NoJobsAvailable, /No job of type 'missing-task' available/)
    end

    # The harness owns its timings. A suite shouldn't inherit a production
    # long-poll just because the initializer setting one is loaded in test.
    it "polls for the harness default, not the configured production timeout" do
      Busybee.default_polling_request_timeout = 45_000

      helper.activate_job("my-task")

      expect(mock_client).to have_received(:activate_jobs).with(
        having_attributes(requestTimeout: 5_000)
      )
    ensure
      Busybee.default_polling_request_timeout = nil
    end

    it "locks an activated job for the harness default, not the configured one" do
      Busybee.default_job_timeout = 90_000

      helper.activate_job("my-task")

      expect(mock_client).to have_received(:activate_jobs).with(having_attributes(timeout: 30_000))
    ensure
      Busybee.default_job_timeout = nil
    end

    it "accepts an ActiveSupport::Duration as the request timeout" do
      helper.activate_job("my-task", timeout: 2.seconds)

      expect(mock_client).to have_received(:activate_jobs).with(
        having_attributes(requestTimeout: 2_000)
      )
    end
  end

  describe "#activate_jobs" do
    # Using plain doubles for protobuf response classes since they're dynamically generated
    # rubocop:disable RSpec/VerifiedDoubles
    let(:raw_jobs) do
      [
        double("Busybee::GRPC::ActivatedJob", key: 1, processInstanceKey: 100, variables: "{}", customHeaders: "{}",
                                              retries: 3),
        double("Busybee::GRPC::ActivatedJob", key: 2, processInstanceKey: 100, variables: "{}", customHeaders: "{}",
                                              retries: 3)
      ]
    end
    let(:activate_response) { double("Busybee::GRPC::ActivateJobsResponse", jobs: raw_jobs) }
    # rubocop:enable RSpec/VerifiedDoubles

    before do
      allow(mock_client).to receive(:activate_jobs).and_return([activate_response])
    end

    it "returns an Array of ActivatedJob" do
      result = helper.activate_jobs("my-task", max_jobs: 2)

      expect(result).to be_an(Array)
      expect(result.map(&:key)).to eq([1, 2])
      expect(result).to all(be_a(Busybee::Testing::ActivatedJob))
    end
  end

  describe "#publish_message" do
    before do
      allow(mock_client).to receive(:publish_message)
    end

    it "publishes a message to Zeebe" do
      expect(mock_client).to receive(:publish_message) do |request| # rubocop:disable RSpec/MessageSpies
        expect(request.name).to eq("order-received")
        expect(request.correlationKey).to eq("order-123")
        expect(JSON.parse(request.variables)).to eq("status" => "received")
        expect(request.timeToLive).to eq(5000)
      end

      helper.publish_message("order-received", correlation_key: "order-123", vars: { status: "received" })
    end

    it "allows custom TTL in milliseconds" do
      expect(mock_client).to receive(:publish_message) do |request| # rubocop:disable RSpec/MessageSpies
        expect(request.timeToLive).to eq(10_000)
      end

      helper.publish_message("msg", correlation_key: "key", ttl: 10_000)
    end

    it "keeps the harness TTL when given ttl: nil, never Busybee.default_message_ttl" do
      Busybee.default_message_ttl = 60_000
      expect(mock_client).to receive(:publish_message) do |request| # rubocop:disable RSpec/MessageSpies
        expect(request.timeToLive).to eq(Busybee::Testing::PUBLISH_MESSAGE_TTL_MS)
      end

      helper.publish_message("msg", correlation_key: "key", ttl: nil)
    ensure
      Busybee.default_message_ttl = nil
    end

    it "accepts ActiveSupport::Duration for TTL" do
      expect(mock_client).to receive(:publish_message) do |request| # rubocop:disable RSpec/MessageSpies
        expect(request.timeToLive).to eq(30_000)
      end

      helper.publish_message("msg", correlation_key: "key", ttl: 30.seconds)
    end
  end

  describe "#set_variables" do
    before do
      allow(mock_client).to receive(:set_variables)
    end

    it "sets variables on a scope, not local to it, as Busybee::Client#set_variables does" do
      expect(mock_client).to receive(:set_variables) do |request| # rubocop:disable RSpec/MessageSpies
        expect(request.elementInstanceKey).to eq(12_345)
        expect(JSON.parse(request.variables)).to eq("foo" => "bar")
        expect(request.local).to be(false)
      end

      helper.set_variables(12_345, { foo: "bar" })
    end

    it "allows local variables" do
      expect(mock_client).to receive(:set_variables) do |request| # rubocop:disable RSpec/MessageSpies
        expect(request.local).to be(true)
      end

      helper.set_variables(12_345, { foo: "bar" }, local: true)
    end
  end

  describe "#assert_process_completed!" do
    before do
      allow(mock_client).to receive(:create_process_instance).
        and_return(double("CreateResponse", processInstanceKey: 99_999)) # rubocop:disable RSpec/VerifiedDoubles
    end

    it "returns true when process has completed" do
      allow(mock_client).to receive(:cancel_process_instance).and_raise(GRPC::NotFound)

      helper.with_process_instance("my-process") do
        expect(helper.assert_process_completed!).to be(true)
      end
    end

    it "raises when process is still running" do
      allow(mock_client).to receive(:cancel_process_instance)

      helper.with_process_instance("my-process") do
        expect { helper.assert_process_completed! }.
          to raise_error(Busybee::Testing::ProcessStillRunning, /Process instance 99999 is still running/)
      end
    end
  end
end
