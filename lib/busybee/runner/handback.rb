# frozen_string_literal: true

require "busybee/client/call"
require "busybee/hooks"
require "busybee/logging"
require "busybee/runner/exit_immediately"
require "busybee/worker/shutdown"

module Busybee
  class Runner
    # Handing a job in hand back to the engine unworked, once a stop has reached
    # it: from a run loop, the drain, or an activation's escalation.
    module Handback
      private

      # Hand a job back unworked, then say so however the handback went, unless job
      # hooks are skipped (the fire alarm, an abandoned stop). Worker-lifecycle
      # work, so a failure rides the worker carrier; the job did nothing, reports
      # nothing. An unrecoverable error says so, then propagates from wherever
      # the handback runs.
      def handle_shutdown_job(job)
        return if job_hooks_skipped?

        await_stop_before_handback
        timing_hooks_alone do
          error = hand_back(job)
          fire_job_hooks(:on_job_not_executed, job, error: error)
        end
      rescue Busybee::Worker::Shutdown => e
        declare_unhealthy(e) # a stop is already under way: post-stop, and the handbacks carry on
      rescue Exception => e # rubocop:disable Lint/RescueException
        exit_immediately!(reason: reason_for(e)) if pulls_fire_alarm?(e)
        raise
      end

      # execute_job's choice, for what escaped its chain: hand the job back as an
      # activation's escalation does, or close its execution with close_execution.
      def unstarted_at_shutdown?(job, error, performing)
        error.is_a?(Busybee::Worker::Shutdown) && !performing && job.ready?
      end

      # That job's handback, on the run thread, ahead of its Shutdown propagating.
      def hand_back_unstarted(job, shutdown)
        declare_unhealthy(shutdown)
        handle_shutdown_job(job) # no take_job: a job past its buffer is the run thread's alone
      end

      # Holds a handback until this stop has its reason and its T1, as T2 is
      # held, until the deadline.
      def await_stop_before_handback
        await_stop_claim
        announce_stop_here
        if Thread.current.equal?(@run_thread) # no perform in progress, nor will be; a pump's handback only waits
          start_teardown_clock # whoever announced
          @teardown_moment.set("handing back jobs") # the teardown names its own moments from here on
        end
        @stop_announced.wait(teardown_seconds_left)
      end

      # A handback's deadline runs only while its hooks do (on_job_not_executed,
      # the call hooks), not for the engine call or busybee's work around it.
      def timing_hooks_alone(&) = @teardown_clock.pause { Hooks::Metering.metered_by(@teardown_clock, &) }

      # The wire call, with no deadline of its own; a failure it can recover from,
      # or a call hook's Shutdown in a stop already under way, is the handback's
      # error to report.
      def hand_back(job)
        with_fresh_worker_status(job) { return_job_unworked(job) }
        Logging.info("Handed back #{job.type} job ##{job.key}, #{logged_worker_name} shutting down " \
                     "(#{@stop_reason.get})", job)
        nil
      rescue Busybee::Worker::Shutdown, *RECOVERABLE_ERRORS => e
        Logging.warn("Failed to hand #{job.type} job ##{job.key} back during shutdown", job, error: e)
        e
      end

      # Calls Client#fail_job directly: a handback is not a failure, so nothing is
      # resolved and status stays :ready, never the :failed of a job that ran and lost.
      # At least one retry, which the engine needs to offer the job again.
      def return_job_unworked(job)
        Client::Call.with_job(job) do
          @client.fail_job(job.key, "Worker shutting down",
                           retries: [job.retries, 1].max, backoff: @runtime_config.fail_job_backoff)
        end
      end
    end
  end
end
