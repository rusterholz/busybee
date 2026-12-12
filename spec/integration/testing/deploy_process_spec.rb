# frozen_string_literal: true

require "securerandom"

require "busybee/testing/helpers"

RSpec.describe Busybee::Testing::Helpers, "#deploy_process", :integration do
  let(:non_ascii_path) { File.expand_path("../../fixtures/non_ascii_process.bpmn", __dir__) }

  around do |example|
    saved = Busybee.credential_type
    Busybee.credential_type = :insecure
    example.run
  ensure
    Busybee.credential_type = saved
  end

  it "deploys a BPMN file with names and documentation outside ASCII, under a unique process id" do
    process_id = deploy_process(non_ascii_path, uniquify: true)[:process_id]

    with_process_instance(process_id) { assert_process_completed! }
  end

  it "hands back a process id outside ASCII that starts an instance" do
    process_id = deploy_process(File.expand_path("../../fixtures/non_ascii_id_process.bpmn", __dir__))[:process_id]

    expect(process_id).to eq("bestellung-prüfen")
    with_process_instance(process_id) { assert_process_completed! }
  end

  it "uniquifies to a process id outside ASCII that starts an instance" do
    process_id = deploy_process(non_ascii_path, uniquify: "prüfen-#{SecureRandom.hex(4)}")[:process_id]

    with_process_instance(process_id) { assert_process_completed! }
  end
end
