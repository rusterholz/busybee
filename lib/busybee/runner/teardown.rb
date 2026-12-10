# frozen_string_literal: true

require "busybee/durations"
require "busybee/hooks"
require "busybee/logging"
require "busybee/worker/shutdown"

module Busybee
  class Runner
    # What run!'s ensure does about things that go wrong inside it. The invariant:
    # short of an error the process can't recover from, the ensure completes, or
    # jobs go unreturned and monitoring goes blind. The run finishes whatever happens,
    # so running? reads false once it is over.
    module Teardown
      # Where a stop still is, for the busybee command to name as it abandons it:
      # a hook moment, or the handback; nil once nothing of it is running.
      def stop_moment
        return "on_worker_stop_requested" if @announcing.true? && !@stop_announced.set?

        @teardown_moment.get
      end

      # What the run ended on, once its teardown has begun; nil for a clean end.
      def exit_error = @exit_error

      private

      # run!'s ensure body, and T0's escalation's; exception is what the run exits
      # on, nil when clean. T3 reports, where no exit exception explains the
      # shutdown, a post-stop error and then a contained one.
      def teardown(exception)
        @exit_error = exception
        begin_teardown(exception)
        error = Busybee::Worker::Shutdown.unwrap(exception)
        fire_worker_lifecycle(:stopping_at, :on_worker_stopping, error)
        drain_within_teardown
        error ||= Busybee::Worker::Shutdown.unwrap(post_stop_error) || @teardown_error.get
        fire_worker_lifecycle(:shutdown_at, :on_worker_shutdown, error)
        Logging.info("Stopped #{logged_worker_name} (#{@stop_reason.get})", lifecycle_carrier) unless stop_abandoned?
      ensure
        @teardown_moment.set(nil)
        @run_state.set(:finished)
      end

      # teardown's opening: starts its one deadline, settles the stop's reason,
      # and sees T1 through, or waits it out until the deadline, so T1 precedes T2.
      def begin_teardown(exception)
        await_stop_claim unless exception # a run a sibling closed takes its cascade's reason first
        start_teardown_clock
        exit_immediately!(reason: reason_for(exception)) if exception && pulls_fire_alarm?(exception) # calls would fail
        claim_exit_reason(exception)
        announce_stop_here
        cease_intake # idempotent backstop for an announcement still under way elsewhere
        await_announcement unless exit_immediately?
      end

      # The exit exception's reason, or the fire's a loop left on, claimed before
      # intake closes, or the stream reader's clean-close claim could take it.
      def claim_exit_reason(exception) = claim_reason(exception ? reason_for(exception) : ending_reason)

      # T1 running on another thread, waited for until the deadline.
      def await_announcement
        @teardown_moment.set("on_worker_stop_requested")
        @stop_announced.wait(teardown_seconds_left)
      end

      # handle_shutdown_job's: holds a handback until this stop has its reason
      # and its T1, as T2 is held, until the deadline.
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

      # T0, outside run!'s ensure: an escalation from it aborts the start, so the
      # closing moments run here before it propagates. A Shutdown meeting a stop
      # under way is post-stop, the start aborted all the same: false.
      def fire_worker_started
        Hooks.run(:on_worker_started, worker_status, safe: true)
        true
      rescue Busybee::Worker::Shutdown => e
        won = declare_unhealthy(e)
        teardown(won ? e : nil)
        raise if won

        false
      rescue Exception => e # rubocop:disable Lint/RescueException
        teardown(e)
        raise
      end

      # Stamp a closing moment (T2/T3) and fire its observation-only hook with a
      # fresh Status. error is the classified in-flight exception, shared by both.
      # None once the busybee command has abandoned the stop.
      def fire_worker_lifecycle(stamp, type, error)
        return if stop_abandoned?

        @worker_timestamps.stamp!(stamp)
        @teardown_moment.set(type.to_s)
        contain_teardown_hooks(type) { Hooks.run(type, worker_status(error: error), safe: true) }
      end

      # The ensure's other door: a failing wire call would otherwise skip the
      # rest. Skipped outright once the process must exit immediately or the
      # stop is abandoned; an unrecoverable error inside it says so and
      # propagates, taking the rest of the teardown with it.
      def drain_within_teardown
        return if exit_immediately? || stop_abandoned?

        @teardown_moment.set("handing back jobs")
        drain_on_shutdown
      rescue *RECOVERABLE_ERRORS => e
        @teardown_error.compare_and_set(nil, e)
        Logging.error("Failed to drain #{logged_worker_name} during shutdown, continuing teardown",
                      worker_status, error: e)
      rescue Exception => e # rubocop:disable Lint/RescueException
        exit_immediately!(reason: reason_for(e)) if pulls_fire_alarm?(e)
        raise
      end

      # Process-wide: read where the validating setter put it, never off a runtime config.
      def shutdown_wait_seconds = Busybee::Durations.seconds_from(Busybee.shutdown_wait_timeout)

      def start_teardown_clock = @teardown_clock.start!(shutdown_wait_seconds)
      def teardown_seconds_left = @teardown_clock.remaining || shutdown_wait_seconds

      # A Shutdown from a T1/T2/T3 hook stays here, as does a recoverable error
      # safe: true lets past, each recorded for T3: a worker already tearing down
      # cannot shut down harder. Anything else is recorded for T3 too, raises the
      # fire alarm if it pulls it, and propagates, taking the rest of the
      # teardown with it. Not T0, whose escalation aborts the start: fire_worker_started.
      def contain_teardown_hooks(type)
        yield
      rescue Busybee::Worker::Shutdown => e
        @teardown_error.compare_and_set(nil, e)
        Logging.error("Ignoring shutdown from #{type}, #{logged_worker_name} already shutting down",
                      worker_status, error: e)
      rescue *RECOVERABLE_ERRORS => e
        @teardown_error.compare_and_set(nil, e)
      rescue Exception => e # rubocop:disable Lint/RescueException
        @teardown_error.compare_and_set(nil, e) # first: a teardown on another thread stops waiting at the alarm
        exit_immediately!(reason: reason_for(e)) if pulls_fire_alarm?(e)
        raise
      end
    end
  end
end
