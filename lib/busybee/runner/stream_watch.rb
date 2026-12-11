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
      # the stream's running job count. Returns [jobs, polls] at the moments worth
      # a warning; nil otherwise.
      def poll_answered(found, paused:, streamed:)
        reset unless streamed == @streamed
        @streamed = streamed
        return unless paused && found
        return settle unless @settled

        found.zero? ? reset : count_toward_warning(found) # the pair, at a warning moment
      end

      private

      # Adds a poll that found jobs to the run of them. Returns [jobs, polls] when
      # the run reaches 2, 4, 8 ... polls, so the warning repeats ever more sparsely.
      def count_toward_warning(found)
        @polls += 1
        @jobs += found
        [@jobs, @polls] if @polls >= 2 && power_of_two?(@polls)
      end

      def power_of_two?(number) = number.to_s(2).count("1") == 1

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
