# frozen_string_literal: true

module Busybee
  class Runner
    # Hybrid's evidence that its stream isn't bringing jobs: polls made after a
    # pause keep finding some, with none from the stream since. Main-thread only.
    class StreamWatch
      def initialize
        @streamed = 0
        @settled = false # past the start-up drain's first paused poll
        reset
      end

      # Each poll's answer (nil when refused), whether a pause preceded it, and
      # the stream's running job count. Returns [jobs, polls] at 2, 4, 8 ...
      # polls in a row, the moments worth a warning; nil otherwise.
      def poll_answered(found, paused:, streamed:)
        reset unless streamed == @streamed
        @streamed = streamed
        return unless paused && found
        return settle unless @settled

        found.zero? ? reset : count(found)
      end

      private

      def count(found)
        @polls += 1
        @jobs += found
        [@jobs, @polls] if @polls >= 2 && @polls.nobits?(@polls - 1) # a power of two
      end

      # The first paused poll counts for nothing: its jobs may predate the stream's registering.
      def settle
        @settled = true
        nil
      end

      def reset
        @polls = 0
        @jobs = 0
        nil
      end
    end
  end
end
