# frozen_string_literal: true

require "concurrent"

require "busybee/runner"

module Busybee
  class CLI
    # The busybee command's backstop for a stop that outlives its deadline.
    # Armed for every run, its thread calls the block, once, unless disarmed
    # first: when the latest teardown deadline has passed once every worker's
    # teardown has begun (or its run was refused), or sooner, when one worker's
    # stop is still running past its own deadline while another's has yet to
    # begin; that other worker, a perform included, then ends with the process.
    # Each clock stands still while a handback pauses it, unless the fire alarm
    # is up. It never touches a hook or the thread a hook runs on.
    class Watchdog
      GRACE_SECONDS = 0.1
      private_constant :GRACE_SECONDS

      def initialize(runners, &on_expiry)
        @runners = runners
        @on_expiry = on_expiry
        @wake = Concurrent::Event.new
        @disarmed = Concurrent::AtomicBoolean.new(false)
      end

      def arm!
        @runners.each { |runner| runner.teardown_clock.notify(@wake) }
        Thread.new { @on_expiry.call if expired? }
        self
      end

      def disarm!
        @disarmed.make_true
        @wake.set
      end

      private

      # The grace lets a run whose own bounded waits end at the deadline exit
      # by itself.
      def expired?
        loop do
          @wake.reset
          return false if @disarmed.true?

          left = seconds_left
          @wake.wait(left&.zero? ? GRACE_SECONDS : left)
          return !@disarmed.true? if left&.zero? && seconds_left&.zero?
        end
      end

      # Until every teardown has begun, only the stops still running count, and
      # the first to run out decides; nil while none has started.
      def seconds_left
        all_begun = @runners.all? { |runner| runner.teardown_clock.decided? }
        return remaining(@runners).max || 0 if all_begun

        remaining(@runners.select { |runner| runner.running? || runner.stop_moment }).min
      end

      def remaining(runners)
        through_pauses = Runner.exit_immediately?
        runners.filter_map { |runner| runner.teardown_clock.remaining(through_pauses: through_pauses) }
      end
    end
  end
end
