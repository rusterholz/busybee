#!/usr/bin/env ruby
# frozen_string_literal: true

# What the build-time checks say. Each workflow here is wrong in one way; this
# prints the error each produces. The last three check tasks against the demo
# app's real Busybee::Worker classes, so run it under the gem's bundle:
#   bundle exec ruby docs/proposals/ruby_bpmn_dsl/prototype/examples/mistakes.rb

require "bundler/setup"
require "busybee"
$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "busybee/workflow"

workers = File.expand_path("../../../../../spec/demo/app/workers", __dir__)
require File.join(workers, "oms/update_order_status_worker")
require File.join(workers, "oms/load_order_address_worker")

def mistake(title, &flow)
  Class.new(Busybee::Workflow) { process_id "example" }.tap { |w| w.flow(&flow) }.to_bpmn
  puts "#{title}\n  (no error)\n\n"
rescue Busybee::Workflow::InvalidWorkflow, ArgumentError => e
  puts "#{title}\n#{e.message.gsub(/^/, '  ')}\n\n"
end

mistake "A go_to that tries to leave a subprocess" do
  scope :payment do
    task :charge_card
    go_to :ship
  end
  task :ship
end

mistake "A go_to to a step that isn't there" do
  task :charge_card
  go_to :shipp
end

mistake "A decision branch with no condition" do
  decide :in_stock? do
    branch("Yes") { task :pack }
    branch("No") { task :reorder }
  end
end

mistake "A step after a block that never continues" do
  decide :in_stock? do
    branch("Yes", if: "in_stock") { finish :packed }
    otherwise("No") { finish :rejected }
  end
  task :celebrate
end

mistake "The same id twice" do
  task :notify
  task :notify
end

mistake "A step directly inside a gateway block" do
  parallel :fan_out do
    task :a
  end
end

mistake "A worker that needs a header the task doesn't set" do
  task :mark_order_shipping, worker: Oms::UpdateOrderStatusWorker, input: { order_id: "shipment.order_id" }
end

mistake "An input the worker doesn't declare (a typo)" do
  task :mark_order_shipping, worker: Oms::UpdateOrderStatusWorker, headers: { status: "shipping" },
                             input: { ordr_id: "shipment.order_id" }
end

mistake "An output the worker doesn't return" do
  task Oms::LoadOrderAddressWorker, input: { order_id: "shipment.order_id" },
                                    output: { "destination.lat" => "latitude" }
end

mistake "The same three, written correctly" do
  task :mark_order_shipping, worker: Oms::UpdateOrderStatusWorker, headers: { status: "shipping" },
                             input: { order_id: "shipment.order_id" }
  task Oms::LoadOrderAddressWorker, input: { order_id: "shipment.order_id" },
                                    output: { "destination.lat" => "lat", "destination.lon" => "lon" }
end
