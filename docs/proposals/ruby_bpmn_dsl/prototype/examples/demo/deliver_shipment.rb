# frozen_string_literal: true

# The demo app's deliver_shipment.bpmn, the most involved of the three: two
# parallel sections, three decisions, and a wait for a correlated message.
class DeliverShipment < Busybee::Workflow
  flow do
    start "Start:\nShipment Packed"

    parallel :prepare_delivery, join: :ready_to_deliver do
      branch do
        task :assign_driver,
             input: { shipment_id: "shipment.id" },
             output: { "driver.id" => "driver_id", "driver.name" => "driver_name",
                       "driver_request.id" => "request_id" }

        decide :driver_assigned?, merge: :driver_merge do
          branch "Yes", if: "driver.id != null"
          otherwise "No" do
            wait_for :wait_for_driver, "Wait for\nDriver", message("driver_available", key: "driver_request.id"),
                     output: { "driver.id" => "driver_id", "driver.name" => "driver_name" }
          end
        end
      end

      branch do
        task :load_order_address,
             input: { order_id: "shipment.order_id" },
             output: { "destination.lat" => "lat", "destination.lon" => "lon" }

        task :calculate_distance, "Calculate Delivery Distance", headers: { algorithm: "pythagorean" },
             input: { from_lat: "shipment.warehouse.address.lat", from_lon: "shipment.warehouse.address.lon",
                      to_lat: "destination.lat", to_lon: "destination.lon" },
             output: { "shipment.distance" => "distance" }
      end
    end

    mark_shipment :in_transit, "Mark In Transit", output: { "shipment.was_first_in_transit" => "first_in_transit" }

    decide :first_shipment_in_transit?, "First In Transit?" do
      branch "Yes", if: "shipment.was_first_in_transit = true" do
        mark_order :shipping
      end
      otherwise "No"
    end

    task :simulate_delivery_run, "Deliver Shipment",
         input: { shipment_id: "shipment.id", distance: "shipment.distance" }

    parallel :after_delivery, join: :para_merge do
      branch do
        task :complete_driver_delivery,
             input: { driver_id: "driver.id", shipment_id: "shipment.id", distance: "shipment.distance" }
      end

      branch do
        mark_shipment :delivered, output: { "shipment.was_final_delivery" => "all_delivered" }

        decide :all_shipments_delivered?, merge: :order_merge do
          branch "Yes", if: "shipment.was_final_delivery = true" do
            mark_order :fulfilled
          end
          otherwise "No"
        end
      end
    end

    finish "End:\nShipment Delivered"
  end

  # One worker handles every status change, told which by a header. In the
  # Modeler that is the same task configured by hand four times; here it is a
  # method.

  def mark_shipment(status, name = nil, output: {})
    task :"mark_shipment_#{status}", *name, type: "update_shipment_status", headers: { status: status.to_s },
                                            input: { shipment_id: "shipment.id", order_id: "shipment.order_id" },
                                            output: output
  end

  def mark_order(status)
    task :"mark_order_#{status}", type: "update_order_status", headers: { status: status.to_s },
                                  input: { order_id: "shipment.order_id" }
  end
end
