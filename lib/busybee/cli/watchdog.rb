# frozen_string_literal: true

require "concurrent"

require "busybee/runner"

module Busybee
  class CLI
    # The busybee command's backstop for a stop that outlives its deadline.
    # Armed for every run, its thread waits until every worker's teardown has
    # begun, or its run was refused, then until the latest teardown deadline
    # passes: standing still while a handback pauses the clock, unless the fire
    # alarm is up. Then it calls the block, once, unless disarmed first. It never
    # touches a hook or the thread a hook runs on.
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
        Thread.new { @on_expiry.call if teardowns_begun? && deadline_passed? }
        self
      end

      def disarm!
        @disarmed.make_true
        @wake.set
      end

      private

      def teardowns_begun?
        loop do
          @wake.reset
          return false if @disarmed.true?
          return true if @runners.all? { |runner| runner.teardown_clock.decided? }

          @wake.wait
        end
      end

      # The grace lets a run whose own bounded waits end at the deadline exit
      # by itself.
      def deadline_passed?
        loop do
          @wake.reset
          return false if @disarmed.true?

          left = seconds_left
          @wake.wait(left.zero? ? GRACE_SECONDS : left)
          return !@disarmed.true? if left.zero? && seconds_left.zero?
        end
      end

      def seconds_left
        through_pauses = Runner.exit_immediately?
        @runners.filter_map { |runner| runner.teardown_clock.remaining(through_pauses: through_pauses) }.max || 0
      end
    end
  end
end
