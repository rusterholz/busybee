#!/usr/bin/env ruby
# frozen_string_literal: true

# Compiles every example workflow to out/<process_id>.bpmn.
#   ruby examples/build.rb

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "busybee/workflow"

Dir[File.expand_path("{demo,showcase}/*.rb", __dir__)].each { |file| require file }

out = File.expand_path("../out", __dir__)
ObjectSpace.each_object(Class).select { |c| c < Busybee::Workflow }.sort_by(&:name).each do |workflow|
  path = File.join(out, "#{workflow.process_id}.bpmn")
  File.write(path, workflow.to_bpmn)
  nodes = workflow.process.nodes_by_id.size
  puts format("%-28<name>s -> out/%<file>s  (%<nodes>d elements, %<flows>d flows)",
              name: workflow.name, file: File.basename(path), nodes: nodes, flows: workflow.process.all_flows.size)
end
