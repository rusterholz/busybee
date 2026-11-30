# frozen_string_literal: true

# The demo app's prepare_order.bpmn: fan out, enrich each element of two
# collections in multi-instance subprocesses, join, plan, create.
class PrepareOrder < Busybee::Workflow
  flow do
    start "Start:\nOrder Submitted"

    parallel :load_all_data, join: [:all_data_loaded, "All Data Loaded"] do
      branch do
        task :load_warehouses, "Load Warehouse Data", output: { warehouses: "warehouses" }

        each :calculate_warehouse_distances,
             in: "warehouses", as: :warehouse, collect: "warehouse", into: :warehouses do
          task :calculate_distance, headers: { algorithm: "pythagorean" },
                                    input: { from_lat: "warehouse.address.lat", from_lon: "warehouse.address.lon",
                                             to_lat: "order.address.lat", to_lon: "order.address.lon" },
                                    output: { "warehouse.distance" => "distance" }
        end
      end

      branch do
        each :check_availability, "Check Item Availability",
             in: "order.items", as: :item, collect: "item", into: :items_with_availability do
          task :load_item_availability, "Load Availability",
               input: { item_type: "item.type", quantity: "item.quantity" },
               output: { "item.available_at" => "warehouse_ids" }
        end
      end
    end

    task :plan_shipments,
         input: { warehouses: "warehouses", items: "items_with_availability" },
         output: { planned_shipments: "planned_shipments" }

    each :create_planned_shipments,
         in: "planned_shipments", as: :planned_shipment, collect: "created_shipment", into: :created_shipments do
      task :create_shipment,
           input: { order_id: "order.id", warehouse_id: "planned_shipment.warehouse_id",
                    items: "planned_shipment.items" },
           output: { "created_shipment.id" => "shipment_id", "created_shipment.item_count" => "item_count" }
    end

    task :mark_order_prepared, type: "update_order_status", headers: { status: "processing" },
                               input: { order_id: "order.id" }

    finish "Done:\nOrder Prepared"
  end
end
