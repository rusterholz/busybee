# frozen_string_literal: true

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
end
