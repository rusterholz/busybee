# frozen_string_literal: true

require "concurrent"

module Busybee
  class Runner
    # One deadline per teardown, set once as it begins: every bounded wait after
    # that takes what is left, and the busybee command's watchdog ends the process
    # once nothing is. It stands still while a job is handed back, a call with no
    # deadline of its own, unless asked to run through the pause (the fire alarm).
    # Thread-safe: the runner starts and pauses it, other threads read it.
    class TeardownClock
      def initialize
        @lock = Mutex.new
        @started = Concurrent::Event.new
        @pauses = 0
        @watchers = []
      end

      # Starts the clock with this many seconds; false if it was already running.
      def start!(seconds) # rubocop:disable Naming/PredicateMethod
        watchers = @lock.synchronize do
          return false if @started_at || @cancelled

          @started_at = now
          @expires_at = @started_at + seconds
          @watchers.dup
        end
        @started.set
        watchers.each(&:set)
        true
      end

      # A run refused before it began has no teardown, so its clock never starts.
      def cancel!
        @lock.synchronize do
          @cancelled = true unless @started_at
          @watchers.dup
        end.each(&:set)
        nil
      end

      def started? = @started.set?
      def decided? = started? || @lock.synchronize { @cancelled } || false

      # Sets event once the clock starts or is canceled, at once if it has been.
      def notify(event)
        @lock.synchronize { @watchers << event }
        event.set if decided?
      end

      # Blocks until the clock starts, or for timeout seconds; true once started.
      def wait_until_started(timeout = nil) = @started.wait(timeout)

      # Seconds left, never negative, or nil before the start.
      def remaining(through_pauses: false)
        @lock.synchronize do
          next nil unless @started_at

          stood_still_at = @paused_at unless through_pauses
          [@expires_at - (stood_still_at || now), 0].max
        end
      end

      def expired?(through_pauses: false) = remaining(through_pauses: through_pauses)&.zero? || false

      # Milliseconds since the start, pauses included, or nil before it.
      def elapsed_ms
        started_at = @lock.synchronize { @started_at }
        ((now - started_at) * 1000).round if started_at
      end

      # Runs the block with the clock standing still, the deadline moving out by
      # however long it took; nested and concurrent pauses count once. Before the
      # start there is nothing to pause.
      def pause
        return yield unless started?

        @lock.synchronize { @paused_at = now if (@pauses += 1) == 1 }
        begin
          yield
        ensure
          @lock.synchronize do
            if (@pauses -= 1).zero?
              @expires_at += now - @paused_at
              @paused_at = nil
            end
          end
        end
      end

      private

      def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
