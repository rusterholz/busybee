# frozen_string_literal: true

# A workflow written to exercise the parts of the DSL the demo app's three
# processes don't reach: an early exit, a loop, boundary handlers that rejoin
# and that don't, a race between events, a backwards go_to, a called process,
# and something that can happen at any time.
class FulfilOrder < Busybee::Workflow
  flow do
    start "Order placed"

    task :check_stock, input: { items: "order.items" }, output: { in_stock: "in_stock" }

    # A guard clause. The branch ends, so nothing rejoins and the main line
    # carries straight on.
    decide :in_stock? do
      branch "No", if: "in_stock = false" do
        task :notify_out_of_stock
        finish :order_rejected
      end
      otherwise "Yes"
    end

    # Several steps under one deadline. `on` in a scope's block is a boundary
    # event on the whole scope.
    scope :take_payment do
      repeat :payment_settled?, until: 'payment.status = "settled"', again: "No", done: "Yes" do
        task :charge_card, input: { amount: "order.total" }, output: { payment: "payment" } do
          # Like `rescue`: handle it, then carry on from after the task.
          on error("CARD_DECLINED") do
            task :request_new_card, input: { customer_id: "order.customer_id" }
          end
        end
      end

      on timer("P2D") do
        task :cancel_order
        finish :payment_timed_out
      end
    end

    task :pack_order do
      # Non-interrupting: packing continues, and a reminder goes out every hour.
      on timer(cycle: "R/PT1H"), interrupting: false do
        task :nudge_warehouse
      end
    end

    # Whichever happens first.
    first_of :await_courier do
      on message("courier_collected", key: "order.id")
      on timer("PT48H") do
        task :rebook_courier
        go_to :await_courier
      end
    end

    call :deliver, "Deliver Shipment", process: "deliver_shipment", input: { shipment: "order.shipment" }

    finish "Order fulfilled"

    # At any point while the order is open.
    whenever message("order_cancelled", key: "order.id"), :cancellation do
      task :refund_payment
      finish :order_cancelled, terminate: true
    end
  end
end
