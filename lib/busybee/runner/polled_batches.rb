# frozen_string_literal: true

require "concurrent"

require "busybee/hooks/metering"
require "busybee/logging"

module Busybee
  class Runner
    # For runners that fetch by polling (Polling, and Hybrid's backlog drain): a
    # kill partway through a fetched batch leaves its unstarted jobs to the
    # engine's timeout, and says so, uncounted.
    #
    # A batch that hands one job back hands back the rest, intake being closed
    # for good, so from its first handback to its end is one handback phase:
    # the deadline stands still for the engine's reads and busybee's work
    # between handbacks too, and runs for the on_job_activated hooks there.
    module PolledBatches
      def initialize(...)
        super
        @in_batch = Concurrent::AtomicBoolean.new(false)
        @batch_handing_back = false # the run's thread's alone
      end

      def kill!(...)
        super
        Logging.warn("Discarding any unstarted jobs from the last fetch on kill! of #{logged_worker_name}") if
          @in_batch.true?
      end

      private

      # Client#with_each_job, marked as a batch in progress for kill!.
      def each_polled_job(**options)
        @client.with_each_job(job_type, **options) do |job|
          @in_batch.make_true
          yield job
        end
      ensure
        @in_batch.make_false
        end_batch_handback
      end

      # Teardown's, also opening a batch's handback phase at its first handback.
      def timing_hooks_alone(&)
        begin_batch_handback if @in_batch.true? && on_run_thread? # after its wait for the announcement, which counts
        super
      end

      def activate_job(job, **options)
        return super unless @batch_handing_back && on_run_thread?

        Hooks::Metering.metered_by(@teardown_clock) { super }
      end

      def begin_batch_handback
        return if @batch_handing_back

        @teardown_clock.pause!
        @batch_handing_back = true
      end

      def end_batch_handback
        return unless @batch_handing_back

        @batch_handing_back = false
        @teardown_clock.resume!
      end

      def on_run_thread? = Thread.current.equal?(@run_thread)
    end
  end
end
