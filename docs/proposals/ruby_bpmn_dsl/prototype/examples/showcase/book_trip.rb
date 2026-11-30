# frozen_string_literal: true

# Layer 2 in use. Every construct here expands into several BPMN elements.
class BookTrip < Busybee::Workflow
  flow do
    start "Trip requested"

    guard :within_budget?, "trip.cost <= budget", otherwise: :over_budget do
      task :notify_requester
    end

    approval :manager_sign_off, by: "managers", form: "trip-sign-off" do
      finish :trip_declined
    end

    saga :bookings, on_failure: -> { apologise_and_stop } do
      task :book_flight, undo: :cancel_flight
      task :book_hotel, undo: :cancel_hotel

      retrying :payment, on: error("CARD_BUSY"), attempts: 3, wait: "PT1M",
                         give_up: -> { finish :payment_abandoned, error: "PAYMENT_FAILED" } do
        task :charge_card
      end
    end

    task :send_itinerary
    finish "Trip booked"
  end

  def apologise_and_stop
    task :apologise
    finish :trip_not_booked
  end
end
