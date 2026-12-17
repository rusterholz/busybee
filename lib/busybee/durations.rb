# frozen_string_literal: true

require "active_support/duration"

require "busybee/logging"

module Busybee
  # The one reader of duration-ish input, for every surface that takes one: a
  # number of milliseconds, an ActiveSupport::Duration, or a numeric String.
  # Values are stored as written, fractions included, and converted once, by
  # whichever consumer needs them.
  module Durations
    # The least each knob takes, both spellings listed: positive where 0 would be
    # a lease, a pause or a grace period of nothing; anything for request_timeout,
    # whose 0 and negatives are Zeebe's own. A name not listed takes 0 and up.
    FLOORS = {
      **%i[job_timeout default_job_timeout backpressure_delay default_backpressure_delay max_poll_backoff
           default_max_poll_backoff grpc_keepalive_interval grpc_keepalive_timeout
           shutdown_wait_timeout].to_h { |knob| [knob, :positive] },
      **%i[fail_job_backoff default_fail_job_backoff default_message_ttl grpc_retry_delay buffer_throttle
           default_buffer_throttle].to_h { |knob| [knob, :non_negative] },
      **%i[request_timeout default_polling_request_timeout].to_h { |knob| [knob, :any] }
    }.freeze

    # A duration below its knob's threshold is likelier a units slip (seconds written
    # for milliseconds, a factor of 1000) than a choice, so it warns. Thresholds sit
    # one to two orders under each default; both spellings of a knob are listed,
    # not derived. buffer_throttle's sub-millisecond values are a documented cap.
    IMPLAUSIBLE_BELOW_MS = {
      default_job_timeout: 1_000,
      job_timeout: 1_000,
      default_polling_request_timeout: 1_000,
      request_timeout: 1_000,
      default_max_poll_backoff: 1_000,
      max_poll_backoff: 1_000,
      grpc_keepalive_interval: 1_000,
      grpc_keepalive_timeout: 1_000,
      default_message_ttl: 100,
      default_fail_job_backoff: 100,
      fail_job_backoff: 100,
      default_backpressure_delay: 100,
      backpressure_delay: 100,
      shutdown_wait_timeout: 1_000,
      grpc_retry_delay: 50
    }.freeze

    class << self
      # Whole milliseconds, coercive rather than validating: defaults already applied.
      def milliseconds_from(value)
        value.is_a?(ActiveSupport::Duration) ? value.in_milliseconds.to_i : value.to_i
      end

      # Seconds, an Integer read as milliseconds. to_f, not in_seconds, which
      # truncates: 0.25.seconds would arrive as "don't wait at all".
      def seconds_from(value)
        value.is_a?(ActiveSupport::Duration) ? value.to_f : value / 1000.0
      end

      # Validating form for a duration from config or a call that sends one: the value
      # to use, or ArgumentError (the worker DSL rewraps it). Fractions survive to
      # truncate at the wire, so one contract covers a job timeout and buffer_throttle's
      # sub-millisecond values. A Duration answers is_a?(Numeric) truthfully enough here.
      # surface: :yaml for a value read from YAML, whose units-slip remedy can't be 30.seconds.
      def validate!(name, value, surface: :ruby)
        valid = numeric(name, value)
        refuse_below_floor!(name, value, valid)
        warn_if_implausible(name, valid, surface)
      end

      private

      def numeric(name, value)
        return value if value.is_a?(Numeric)
        return validated_string(name, value) if value.is_a?(String)

        raise ArgumentError,
              "#{name} accepts a number, ActiveSupport::Duration, or numeric String, got #{value.class}"
      end

      def refuse_below_floor!(name, value, valid)
        floor = FLOORS.fetch(name, :non_negative)
        seconds = seconds_from(valid)
        below = floor == :positive ? !seconds.positive? : floor == :non_negative && seconds.negative?
        return unless below

        off = " (false disables it)" if name.start_with?("grpc_keepalive_") # 0 is the usual guess for "off"
        raise ArgumentError, "#{name} must be #{floor.to_s.tr('_', '-')}, got #{value.inspect}#{off}"
      end

      # Advises, never rejects. A units slip lands positive, so only a positive value warns.
      def warn_if_implausible(name, value, surface)
        floor = IMPLAUSIBLE_BELOW_MS[name]
        return value unless floor

        ms = seconds_from(value) * 1000
        return value unless ms.positive? && ms < floor

        shown = readable(ms)
        meant = readable(ms * 1000)
        remedy = surface == :yaml ? "write #{meant}" : "use #{meant} or #{shown}.seconds"
        Logging.warn("#{name}: #{shown}ms seems unusually small for this setting. Durations here are " \
                     "milliseconds; if you meant #{shown} seconds, #{remedy}")
        value
      end

      # Whole values print as integers; 2000.0ms reads like a rounding artifact.
      def readable(number)
        (number % 1).zero? ? number.to_i : number
      end

      def validated_string(name, value)
        return value.to_i if value.match?(/\A-?\d+\z/)
        return value.to_f if value.match?(/\A-?\d+\.\d+\z/)

        raise ArgumentError,
              "#{name} accepts a number, ActiveSupport::Duration, or numeric String, " \
              "got non-numeric String #{value.inspect}"
      end
    end
  end
end
