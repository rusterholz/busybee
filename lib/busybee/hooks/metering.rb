# frozen_string_literal: true

module Busybee
  module Hooks
    # Times hook code alone against a meter (a TeardownClock, across a stop's
    # handbacks): within metered_by, on this thread (fiber-locals), a callback
    # runs meter.counting, and busybee's own work nested in one (an around
    # hook's descent, a log write) runs meter.not_counting. Without a meter,
    # each is a plain yield.
    module Metering
      METER = :busybee_hooks_meter
      COUNTED = :busybee_hooks_counted
      private_constant :METER, :COUNTED

      class << self
        # Uncounted within: a count taken on an outer meter is never undone on this one.
        def metered_by(meter)
          previous = [Thread.current[METER], Thread.current[COUNTED]]
          Thread.current[METER] = meter
          Thread.current[COUNTED] = false
          yield
        ensure
          Thread.current[METER], Thread.current[COUNTED] = previous
        end

        def as_user_code(&)
          meter = Thread.current[METER]
          return yield if meter.nil? || Thread.current[COUNTED]

          while_counted(true) { meter.counting(&) }
        end

        def as_busybee_code(&)
          meter = Thread.current[METER]
          return yield unless meter && Thread.current[COUNTED]

          while_counted(false) { meter.not_counting(&) }
        end

        private

        def while_counted(counted)
          Thread.current[COUNTED] = counted
          yield
        ensure
          Thread.current[COUNTED] = !counted
        end
      end
    end
  end
end
