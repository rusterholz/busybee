# frozen_string_literal: true

module Busybee
  # Delays, in seconds, that grow by a factor up to a cap: min(cap, initial ×
  # factor^n). The caller waits; a Backoff only computes, so whatever waits
  # chooses how a stop cuts the wait short.
  class Backoff
    def initialize(cap:, initial: 1, factor: 2)
      @cap = cap
      @initial = initial
      @factor = factor
      @step = 0
    end

    # The delay for zero-based step i, whatever this Backoff's own progress.
    def delay(step) = [@cap, @initial * (@factor.to_f**step)].min

    # The delay for the current step, then advances; stops advancing at the cap.
    def next_delay
      delay(@step).tap { |seconds| @step += 1 if seconds < @cap }
    end

    def reset
      @step = 0
    end
  end
end
