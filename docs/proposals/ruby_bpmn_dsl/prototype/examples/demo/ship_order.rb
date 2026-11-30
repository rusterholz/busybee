# frozen_string_literal: true

# The demo app's ship_order.bpmn (spec/demo/app/bpmn/ship_order.bpmn), declared
# in Ruby. 146 lines of XML, drawn by hand in Camunda Modeler, become this.
class ShipOrder < Busybee::Workflow
  flow do
    start "Start:\nOrder Ready"

    task :load_order_shipments,
         input: { order_id: "order.id" },
         output: { "order.shipments" => "shipments" }

    each :pack_shipments, "Pick and Pack Shipments", in: "order.shipments", as: :shipment do
      task :simulate_pick_and_pack, "Pick and Pack",
           input: { shipment_id: "shipment.id", item_count: "shipment.item_count" }
      task :mark_shipment_packed, type: "update_shipment_status", headers: { status: "packed" },
                                  input: { shipment_id: "shipment.id" }
    end

    task :mark_order_packed, type: "update_order_status", headers: { status: "packed" },
                             input: { order_id: "order.id" }

    finish "End:\nOrder Packed"
  end
end
