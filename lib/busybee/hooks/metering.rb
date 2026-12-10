# frozen_string_literal: true

module Busybee
  module Hooks
    # Times hook code alone against a meter (a TeardownClock, across a stop's
    # handbacks), per thread (fiber-locals). Without a meter, each wrapper is a
    # plain yield.
    module Metering
      METER = :busybee_hooks_meter
      COUNTED = :busybee_hooks_counted
      private_constant :METER, :COUNTED

      class << self
        # Hook code run inside the block is timed against meter; nests,
        # restoring any outer meter after.
        def metered_by(meter)
          previous = [Thread.current[METER], Thread.current[COUNTED]]
          Thread.current[METER] = meter
          Thread.current[COUNTED] = false # an outer meter's count is never undone on this one
          yield
        ensure
          Thread.current[METER], Thread.current[COUNTED] = previous
        end

        # Wraps a hook's callback: counted (meter.counting) within metered_by.
        def as_user_code(&)
          meter = Thread.current[METER]
          return yield if meter.nil? || Thread.current[COUNTED]

          while_counted(true) { meter.counting(&) }
        end

        # Wraps busybee's own work nested in a callback (an around hook's descent,
        # a log write): uncounted (meter.not_counting).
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
