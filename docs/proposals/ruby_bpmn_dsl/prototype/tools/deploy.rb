#!/usr/bin/env ruby
# frozen_string_literal: true

# Deploys BPMN files to the local Zeebe engine and reports the engine's verdict
# on each. Zeebe validates at deploy time, far more strictly than the XSD.
#   bundle exec ruby docs/proposals/ruby_bpmn_dsl/prototype/tools/deploy.rb out/*.bpmn

require "bundler/setup"
require "busybee"

client = Busybee::Client.new(insecure: true, cluster_address: ENV.fetch("CLUSTER_ADDRESS", "localhost:26500"))
failed = false
ARGV.each do |path|
  result = client.deploy_process(path)
  puts "ACCEPTED  #{File.basename(path)}  #{result.inspect}"
rescue StandardError => e
  failed = true
  puts "REJECTED  #{File.basename(path)}\n#{e.message.gsub(/^/, '    ')}"
end
exit 1 if failed
