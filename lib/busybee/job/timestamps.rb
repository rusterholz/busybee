# frozen_string_literal: true

require "busybee/hooks/timing"

module Busybee
  class Job
    # Lifecycle timestamps for hook instrumentation. Each timestamp is a
    # monotonic + UTC pair, recorded via stamp!(name). Per-moment readers
    # take a kind arg (:utc or :monotonic; default :utc); logging_context
    # dumps the stamped values via the shared Timing#timestamp_hash.
    # Held privately by Job; per-moment readers are delegated up.
    class Timestamps
      include Busybee::Hooks::Timing

      timestamp :activated_at, :execution_started_at, :perform_started_at,
                :perform_finished_at, :resolved_at, :executed_at

      def context_tags
        {}
      end

      def logging_context
        timestamp_hash
      end

      def perform_duration_ms
        elapsed_ms(:perform_started_at, :perform_finished_at)
      end

      def resolution_duration_ms
        elapsed_ms(:execution_started_at, :resolved_at)
      end

      def execution_duration_ms
        elapsed_ms(:execution_started_at, :executed_at)
      end

      def buffer_latency_ms
        elapsed_ms(:activated_at, :execution_started_at)
      end

      def total_duration_ms
        elapsed_ms(:activated_at, :resolved_at)
      end

      def post_resolution_ms
        elapsed_ms(:resolved_at, :executed_at)
      end

      def setup_duration_ms
        elapsed_ms(:execution_started_at, :perform_started_at)
      end

      # The underscore seam, for Client#with_each_job: when the poll answer
      # carrying this job arrived, ahead of activated_at for a batch's later jobs.
      def _received_at!(monotonic) = tap { @received_monotonic = monotonic }

      # Where the job's wait to start counts from on our clock (the late-start warning's).
      def _waiting_since = @received_monotonic || activated_at(:monotonic)
    end
  end
end
