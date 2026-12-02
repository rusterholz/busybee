# frozen_string_literal: true

require "concurrent"

require "busybee/runner/stop_abandoned"
require "busybee/worker/shutdown"

module Busybee
  class Runner
    # Errors a graceful teardown survives. Its counterpart: Client::Call::RECORDED_ERRORS.
    RECOVERABLE_ERRORS = [StandardError].freeze

    # The fire alarm, process-wide and set once by an unrecoverable error or a kill:
    # every runner then skips handbacks, drains and job hooks. The first fire's reason
    # stands (nil means :crash); preallocated, so raising it allocates nothing.
    module ExitImmediately
      EXIT_IMMEDIATELY_REASON = Concurrent::AtomicReference.new(nil)
      private_constant :EXIT_IMMEDIATELY_REASON

      def exit_immediately? = !EXIT_IMMEDIATELY_REASON.get.nil?
      def exit_immediately_reason = EXIT_IMMEDIATELY_REASON.get
      def exit_immediately!(reason: :crash) = EXIT_IMMEDIATELY_REASON.compare_and_set(nil, reason || :crash)

      # Whether an error ends the process's graceful stops: past RECOVERABLE_ERRORS,
      # except a Shutdown, which stops its worker gracefully, and the busybee
      # command's StopAbandoned, already on its way out.
      def pulls_fire_alarm?(error)
        RECOVERABLE_ERRORS.none? { |klass| error.is_a?(klass) } &&
          !error.is_a?(Worker::Shutdown) && !error.is_a?(StopAbandoned)
      end
    end
  end
end
