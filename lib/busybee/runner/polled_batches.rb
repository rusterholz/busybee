# frozen_string_literal: true

require "concurrent"

require "busybee/logging"

module Busybee
  class Runner
    # For runners that fetch by polling (Polling, and Hybrid's backlog drain): a
    # kill partway through a fetched batch leaves its unstarted jobs to the
    # engine's timeout, and says so, uncounted.
    module PolledBatches
      def initialize(...)
        super
        @in_batch = Concurrent::AtomicBoolean.new(false)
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
      end
    end
  end
end
