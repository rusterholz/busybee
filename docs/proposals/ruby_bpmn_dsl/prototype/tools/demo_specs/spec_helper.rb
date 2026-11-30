# frozen_string_literal: true

# Runs the demo app's BPMN specs (spec/demo/spec/bpmn, unmodified) against a
# directory of BPMN files of your choosing. This is the demo's own
# spec/demo/spec/spec_helper.rb with one change: where the files come from.
#
#   BPMN_DIR=docs/proposals/ruby_bpmn_dsl/prototype/out \
#     bundle exec rspec -r ./docs/proposals/ruby_bpmn_dsl/prototype/tools/demo_specs/spec_helper.rb \
#     spec/demo/spec/bpmn

require "bundler/setup"
require "busybee"
require "busybee/testing"

Busybee.credential_type = :insecure

BPMN_DIR = File.expand_path(ENV.fetch("BPMN_DIR"))
DEMO_PROCESSES = %w[prepare_order ship_order deliver_shipment].freeze
ZEEBE_RUNNER = Class.new { include Busybee::Testing::Helpers }.new
raise "Zeebe is not running; start it with tools/zeebe/start.sh" unless ZEEBE_RUNNER.zeebe_available?

RSpec.configure do |config|
  config.disable_monkey_patching!
  config.expect_with(:rspec) { |c| c.syntax = :expect }
  config.define_derived_metadata(file_path: %r{/spec/bpmn/}) { |metadata| metadata[:busybee] = true }

  config.before(:suite) do
    DEMO_PROCESSES.each do |name|
      path = File.join(BPMN_DIR, "#{name}.bpmn")
      ZEEBE_RUNNER.deploy_process(path)
      puts "deployed #{path} (exporter: #{File.read(path)[/exporter="([^"]+)"/, 1]})"
    end
  end
end
