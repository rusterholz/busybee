# frozen_string_literal: true

# Drives real process instances on a real Zeebe engine through workflows that
# exist only as Ruby. Each example compiles a workflow class to BPMN, deploys
# it, and plays the workers by hand with busybee's own testing helpers.
#
#   tools/zeebe/start.sh
#   bundle exec rspec --options /dev/null docs/proposals/ruby_bpmn_dsl/prototype/spec

require "bundler/setup"
require "tmpdir"
require "busybee"
require "busybee/testing"
$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "busybee/workflow"
Dir[File.expand_path("../examples/showcase/*.rb", __dir__)].each { |file| require file }

Busybee.credential_type = :insecure

# A saga on its own, without the human approval step BookTrip puts in front of
# it, and with a quick retry inside so that giving up can be seen to roll back.
class TripSaga < Busybee::Workflow
  flow do
    saga :bookings, on_failure: -> { apologise_and_stop } do
      task :book_flight, undo: :cancel_flight
      task :book_hotel, undo: :cancel_hotel

      retrying :payment, on: error("CARD_BUSY"), attempts: 2, wait: "PT1S",
                         give_up: -> { finish :payment_abandoned, error: "PAYMENT_FAILED" } do
        task :charge_card
      end
    end

    task :send_itinerary
  end

  def apologise_and_stop
    task :apologise
    finish :trip_not_booked
  end
end

class FlakyPayment < Busybee::Workflow
  flow do
    retrying :payment, on: error("CARD_BUSY"), attempts: 2, wait: "PT1S",
                       give_up: -> { task :alert_ops } do
      task :charge_card
    end
    task :send_receipt
  end
end

# Workflow and workers in one file: the flow compiles to BPMN, the blocks
# become Busybee::Worker classes.
class Checkout < Busybee::Workflow
  flow do
    run :price_order do |items:, coupon: nil|
      subtotal = items.sum { |item| item["price"] * item["qty"] }
      { total: coupon == "HALF" ? subtotal / 2.0 : subtotal }
    end

    decide :needs_review? do
      branch "Yes", if: "total > 1000" do
        run(:flag_for_review) { |total:| { review_note: "high value (#{total})" } }
      end
      otherwise "No"
    end

    run :confirm do |total:, review_note: "none"|
      { confirmation: format("charged %.2f, review: %s", total, review_note) }
    end

    task :report
  end
end

# The Layer 1 words the other workflows don't use, in one place.
class Breadth < Busybee::Workflow
  flow do
    any_of :extras, join: :extras_done do
      branch(if: "gift = true") { task :wrap }
      branch(if: "express = true") { task :prioritise }
      otherwise
    end

    task :label_parcel, each: { in: "parcels", as: :parcel, collect: "label", into: :labels },
                        input: { parcel_id: "parcel.id" }
    wait_for :cooling_off, timer("PT1S")
    script :count_labels, set: :label_count, to: "count(labels)"
    task :dispatch

    whenever timer(cycle: "R/PT1S"), :heartbeat, interrupting: false do
      task :beat
    end
  end
end

# An event race, with a go_to back round when the timer wins.
class Race < Busybee::Workflow
  flow do
    first_of :reply_or_timeout do
      on message("reply_received", key: "ticket") do
        task :handle_reply
      end
      on timer("PT1S") do
        task :chase
        go_to :reply_or_timeout
      end
    end
  end
end

# Constructs that can't be driven over gRPC alone; the test is that the engine
# accepts them.
class Accepted < Busybee::Workflow
  flow do
    start "Every hour", :hourly, on: timer(cycle: "R/PT1H")
    start "On demand", :requested, on: message("restock_requested")
    wait_for signal("warehouse_open")
    call :restock, process: "restock" do
      on escalation("RUNNING_LATE"), interrupting: false do
        user_task :chase_supplier, candidate_groups: "buyers", form: "chase-supplier"
      end
      on timer("P1D") do
        finish :restock_abandoned, terminate: true
      end
    end
    finish "Restocked"
  end
end

RSpec.describe "workflows declared in Ruby, on a real engine", :busybee do
  # Compile, deploy under a unique process id, and start an instance.
  def running(workflow, variables = {}, &)
    path = File.join(Dir.mktmpdir, "#{workflow.process_id}.bpmn")
    File.write(path, workflow.to_bpmn)
    with_process_instance(deploy_process(path, uniquify: true)[:process_id], variables, &)
  end

  def nothing_waiting_for(type) = expect { activate_job(type, timeout: 1_500) }.not_to have_available_jobs

  describe FulfilOrder do
    let(:order) { { order: { id: "order-#{SecureRandom.hex(4)}", items: [], total: 40 } } }

    it "leaves by the guard clause when the stock check fails" do
      running(described_class, order) do
        activate_job("check_stock").and_complete(in_stock: false)
        activate_job("notify_out_of_stock").and_complete
        assert_process_completed!
      end
    end

    it "handles a declined card like a rescue, then goes round the loop until payment settles" do
      running(described_class, order) do
        activate_job("check_stock").and_complete(in_stock: true)
        activate_job("charge_card").and_throw_error_event("CARD_DECLINED")
        activate_job("request_new_card").and_complete
        activate_job("charge_card").and_complete(payment: { status: "pending" })
        activate_job("charge_card").and_complete(payment: { status: "settled" })
        activate_job("pack_order").expect_variables(payment: { "status" => "settled" })
      end
    end

    it "can be cancelled at any point by a correlated message, which ends everything" do
      running(described_class, order) do
        activate_job("check_stock").and_complete(in_stock: true)
        activate_job("charge_card")
        publish_message("order_cancelled", correlation_key: order[:order][:id])
        activate_job("refund_payment").and_complete
        assert_process_completed!
      end
    end

    it "can still be cancelled later on, while it waits for the courier" do
      running(described_class, order) do
        activate_job("check_stock").and_complete(in_stock: true)
        activate_job("charge_card").and_complete(payment: { status: "settled" })
        activate_job("pack_order").and_complete
        publish_message("order_cancelled", correlation_key: order[:order][:id])
        activate_job("refund_payment").and_complete
        assert_process_completed!
      end
    end
  end

  describe TripSaga do
    it "books everything and carries on when nothing fails" do
      running(described_class) do
        %w[book_flight book_hotel charge_card send_itinerary].each { |type| activate_job(type).and_complete }
        assert_process_completed!
      end
    end

    it "undoes every completed step when a later one fails, then fails as a whole" do
      running(described_class) do
        activate_job("book_flight").and_complete
        activate_job("book_hotel").and_complete
        activate_job("charge_card").and_throw_error_event("CARD_DECLINED")
        activate_job("cancel_flight").and_complete
        activate_job("cancel_hotel").and_complete
        activate_job("apologise").and_complete
        nothing_waiting_for("send_itinerary")
        assert_process_completed!
      end
    end

    it "undoes only what had been done" do
      running(described_class) do
        activate_job("book_flight").and_complete
        activate_job("book_hotel").and_throw_error_event("NO_ROOMS")
        activate_job("cancel_flight").and_complete
        nothing_waiting_for("cancel_hotel")
        activate_job("apologise").and_complete
        assert_process_completed!
      end
    end

    it "rolls back when a retry inside it runs out of attempts" do
      running(described_class) do
        activate_job("book_flight").and_complete
        activate_job("book_hotel").and_complete
        activate_job("charge_card").and_throw_error_event("CARD_BUSY")
        activate_job("charge_card", timeout: 8_000).and_throw_error_event("CARD_BUSY")
        activate_job("cancel_flight").and_complete
        activate_job("cancel_hotel").and_complete
        activate_job("apologise").and_complete
        assert_process_completed!
      end
    end
  end

  describe FlakyPayment do
    it "tries again after a pause, and carries on once it works" do
      running(described_class) do
        activate_job("charge_card").and_throw_error_event("CARD_BUSY")
        activate_job("charge_card", timeout: 8_000).and_complete
        activate_job("send_receipt").and_complete
        assert_process_completed!
      end
    end

    it "gives up after the last attempt" do
      running(described_class) do
        activate_job("charge_card").and_throw_error_event("CARD_BUSY")
        activate_job("charge_card", timeout: 8_000).and_throw_error_event("CARD_BUSY")
        activate_job("alert_ops").and_complete
        activate_job("send_receipt").and_complete
        assert_process_completed!
      end
    end
  end

  describe Checkout do
    # Stand in for `busybee Checkout`: run each generated worker class, through
    # its real lifecycle, over whatever jobs of its type are waiting.
    def work_off(workflow)
      client = Busybee::Client.new(insecure: true, cluster_address: Busybee.cluster_address)
      workflow.workers.each do |worker|
        client.with_each_job(worker.job_type, request_timeout: 1_000) { |job| worker.perform_job(job) }
      end
    end

    it "runs inline Ruby steps as real workers, with the engine routing between them" do
      running(described_class, items: [{ price: 600, qty: 2 }]) do
        work_off(described_class)
        activate_job("report").expect_variables(
          total: 1200, review_note: "high value (1200)", confirmation: "charged 1200.00, review: high value (1200)"
        )
      end
    end

    it "takes the other branch for other data, and applies the block's own defaults" do
      running(described_class, items: [{ price: 30, qty: 2 }], coupon: "HALF") do
        work_off(described_class)
        activate_job("report").expect_variables(total: 30.0, confirmation: "charged 30.00, review: none")
      end
    end
  end

  describe Breadth do
    it "runs the inclusive branches that apply, a multi-instance task, a timer and a script" do
      running(described_class, gift: true, express: true, parcels: [{ id: "p1" }, { id: "p2" }]) do
        activate_job("wrap").and_complete
        activate_job("prioritise").and_complete
        activate_jobs("label_parcel", expected: 2).each_with_index { |job, i| job.and_complete(label: "L#{i}") }
        activate_job("dispatch", timeout: 8_000).expect_variables(label_count: 2)
        activate_job("beat")
      end
    end

    it "skips the inclusive branches that don't apply" do
      running(described_class, gift: false, express: false, parcels: [{ id: "p1" }]) do
        nothing_waiting_for("wrap")
        activate_job("label_parcel").expect_variables(parcel_id: "p1")
      end
    end
  end

  describe Race do
    let(:ticket) { "ticket-#{SecureRandom.hex(4)}" }

    it "takes the message arm when the message comes first" do
      running(described_class, ticket: ticket) do
        publish_message("reply_received", correlation_key: ticket)
        activate_job("handle_reply").and_complete
        assert_process_completed!
      end
    end

    it "takes the timer arm otherwise, then jumps back and waits again" do
      running(described_class, ticket: ticket) do
        activate_job("chase", timeout: 8_000).and_complete
        publish_message("reply_received", correlation_key: ticket)
        activate_job("handle_reply").and_complete
        assert_process_completed!
      end
    end
  end

  describe Accepted do
    it "is accepted by the engine" do
      path = File.join(Dir.mktmpdir, "accepted.bpmn")
      File.write(path, described_class.to_bpmn)
      expect(deploy_process(path, uniquify: true)[:process_id]).to be_a(String)
    end
  end

  describe Unstructured do
    it "starts D after B alone, but holds C until A is done too" do
      running(described_class) do
        activate_job("b").and_complete
        activate_job("d").and_complete
        nothing_waiting_for("c")
        activate_job("a").and_complete
        activate_job("c").and_complete
        assert_process_completed!
      end
    end
  end
end
