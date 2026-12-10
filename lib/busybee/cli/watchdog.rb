# frozen_string_literal: true

require "concurrent"

require "busybee/runner"

module Busybee
  class CLI
    # The busybee command's backstop for a stop that outlives its teardown
    # deadline. Armed for every run, its thread calls the block once the
    # deadline expires (see seconds_left), unless disarmed first. It never
    # touches a hook or the thread a hook runs on.
    class Watchdog
      GRACE_SECONDS = 0.5 # lets a run whose own bounded waits end at the deadline exit by itself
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

      # The watchdog thread's wait: true once the deadline has passed and stayed
      # passed through the grace, false once disarmed.
      def expired?
        loop do
          @wake.reset
          return false if @disarmed.true?

          left = seconds_left
          @wake.wait(left&.zero? ? GRACE_SECONDS : left)
          return !@disarmed.true? if left&.zero? && seconds_left&.zero?
        end
      end

      # Seconds to expiry; nil while no teardown has started. Once every
      # teardown has begun (or its run was refused), the latest deadline decides.
      # Until then, the first to run out among runs still under way, so a
      # worker whose stop has yet to begin, a perform included, ends with the process.
      def seconds_left
        all_begun = @runners.all? { |runner| runner.teardown_clock.decided? }
        return remaining(@runners).max || 0 if all_begun

        remaining(@runners.select(&:running?)).min
      end

      def remaining(runners)
        through_pauses = Runner.exit_immediately? # clocks stand still for a handback, unless the fire alarm is up
        runners.filter_map { |runner| runner.teardown_clock.remaining(through_pauses: through_pauses) }
      end
    end
  end
end
