# frozen_string_literal: true

module Busybee
  class Runner
    # One deadline per teardown, set once as it begins: every bounded wait after
    # that takes what is left, and the busybee command's watchdog ends the process
    # once nothing is. It stands still while jobs are handed back, except while
    # user code runs there (counting), unless asked to run through the pause (the
    # fire alarm). Thread-safe: the runner starts and pauses it, others read it.
    class TeardownClock
      MONOTONIC = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
      private_constant :MONOTONIC

      def initialize(now: MONOTONIC)
        @now = now # a callable giving monotonic seconds
        @lock = Mutex.new
        @pauses = 0
        @counting = 0
        @watchers = []
      end

      # Starts the clock with this many seconds; false if it was already running.
      def start!(seconds) # rubocop:disable Naming/PredicateMethod
        watchers = @lock.synchronize do
          return false if @started_at || @canceled

          @started_at = now
          @expires_at = @started_at + seconds
          @paused_at = @started_at if standing_still?
          @watchers.dup
        end
        watchers.each(&:set)
        true
      end

      # For a run refused before it began, which has no teardown: the clock
      # never starts, and its watchers learn it's decided.
      def cancel!
        @lock.synchronize do
          @canceled = true unless @started_at
          @watchers.dup
        end.each(&:set)
        nil
      end

      def started? = @lock.synchronize { !@started_at.nil? }
      def decided? = @lock.synchronize { !@started_at.nil? || @canceled || false }

      # Sets event once the clock starts or is canceled, at once if it has been.
      def notify(event)
        @lock.synchronize { @watchers << event }
        event.set if decided?
      end

      # Seconds left, never negative, or nil before the start.
      def remaining(through_pauses: false)
        @lock.synchronize do
          next nil unless @started_at

          stood_still_at = @paused_at unless through_pauses
          [@expires_at - (stood_still_at || now), 0].max
        end
      end

      # Milliseconds since the start, pauses included, or nil before it.
      def elapsed_ms
        started_at = @lock.synchronize { @started_at }
        ((now - started_at) * 1000).round if started_at
      end

      # Runs the block with the clock standing still, the deadline moving out by
      # however long it stood; nested and concurrent pauses count once.
      def pause(&) = adjusting(:@pauses, &)

      # pause, for a stretch no one block spans: each pause! ends with one resume!.
      def pause! = adjust(:@pauses, 1)
      def resume! = adjust(:@pauses, -1)

      # Runs the block with the clock running, even inside a pause, while any
      # thread counts; not_counting undoes one count for a block nested in it.
      def counting(&) = adjusting(:@counting, &)
      def not_counting(&) = adjusting(:@counting, -1, &)

      private

      def standing_still? = @pauses.positive? && @counting.zero?

      def adjusting(counter, step = 1)
        adjust(counter, step)
        begin
          yield
        ensure
          adjust(counter, -step)
        end
      end

      # Moves the deadline out by a standstill as it ends; nothing before the start.
      def adjust(counter, step)
        @lock.synchronize do
          was = standing_still?
          instance_variable_set(counter, instance_variable_get(counter) + step)
          next unless @started_at && was != standing_still?

          if was
            @expires_at += now - @paused_at
            @paused_at = nil
          else
            @paused_at = now
          end
        end
      end

      def now = @now.call
    end
  end
end
