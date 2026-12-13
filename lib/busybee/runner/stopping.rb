# frozen_string_literal: true

require "active_support/core_ext/module/delegation"
require "concurrent"

require "busybee/durations"
require "busybee/grpc/error"
require "busybee/hooks"
require "busybee/logging"
require "busybee/runner/teardown_clock"
require "busybee/worker/shutdown"

module Busybee
  class Runner
    # How a stop is claimed, announced and given its reason. The set-once reason
    # is the claim: its setter owns the stop and records its error in the exit
    # slot (a loser's goes to the post-stop slot). It then announces the stop,
    # unless another of the worker's threads got there first, or, ahead of any
    # accepted run, logs that the worker never started. reason_for,
    # pulls_fire_alarm? and the fire alarm decide the reason; last, the fetch loops'
    # gRPC policy: claim the stop, or wait out backpressure_delay unless announced.
    module Stopping
      # A stop! in two halves, for Multi to close every child's intake before it
      # announces any. The first claims the stop and closes intake, firing nothing;
      # the second announces what the first claimed, or is a plain stop!. A kill!,
      # or the worker itself once it needs it, may announce it first, even before
      # Multi has closed the next child's.
      def stop_intake!(reason:)
        raise ArgumentError, "stop reason must be a Symbol, got #{reason.class}" unless reason.is_a?(Symbol)

        case claim_stop_unannounced(reason)
        when :refused
          cancel_teardown
          log_stop_before_start
        when :owed then cease_intake
        end
      end

      def finish_stop!(reason:)
        stop!(reason: reason)
        deliver_owed_announcement
      end

      # Multi's, on the thread claiming a sibling's stop: no new jobs, and no
      # reason or hook here; the cascade brings both.
      def close_intake!
        @intake_closed.make_true
        cease_intake
      end

      # Multi's: called with this runner on whichever thread wins its stop's
      # claim, right after it; another thread may announce the stop meanwhile.
      def when_stop_claimed(&block) = (@when_stop_claimed = block)

      # The busybee command's exit: no teardown or job hook runs after, on any thread.
      def abandon_stop! = @stop_abandoned.make_true

      private

      def stop_abandoned? = @stop_abandoned.true?
      def job_hooks_skipped? = exit_immediately? || stop_abandoned?
      def intake_closed? = stopping? || closed_by_sibling?
      def closed_by_sibling? = @intake_closed.true?

      # Sets the reason once; a nil reason claims nothing. report: false where a
      # lock is held: the caller reports once it lets go.
      def claim_reason(reason, report: true) # rubocop:disable Naming/PredicateMethod
        return false unless reason && @stop_reason.compare_and_set(nil, reason)

        @stop_claimed.set
        report_stop_claimed if report
        true
      end

      def report_stop_claimed = @when_stop_claimed&.call(self)

      # A run a sibling closed waits for the cascade's reason before it hands
      # back or tears down; a cascade that never comes ends with the process.
      def await_stop_claim
        @stop_claimed.wait if closed_by_sibling? && @stop_reason.get.nil?
      end

      # A stop's effects, once per run, on whichever thread gets here first:
      # intake ceasing, its log line, and T1. None once the stop is abandoned.
      def announce_stop
        return if stop_abandoned? || !@announcing.make_true

        begin
          start_teardown_clock if Thread.current.equal?(@run_thread) # no perform in progress there
          @worker_timestamps.stamp!(:stop_requested_at)
          cease_intake # before the line, whose write may be slow, and before T1 fires (close-before-fire)
          Logging.info("Stopping #{logged_worker_name} (#{@stop_reason.get})", lifecycle_carrier)
          t1 = :on_worker_stop_requested
          contain_teardown_hooks(t1) { Hooks.run(t1, worker_status, safe: true) }
        ensure
          @stop_announced.set # the teardown waits on it, so T1 also comes before T2
        end
      end

      def initialize_stop_state
        @stop_reason = Concurrent::AtomicReference.new(nil)
        @run_state = Concurrent::AtomicReference.new(nil) # :accepted then :finished, or :refused; never nil again
        @run_lock = Mutex.new # deciding the run; never held across hooks
        @announcing = Concurrent::AtomicBoolean.new(false)
        @announcement_owed = Concurrent::AtomicBoolean.new(false) # claimed by stop_intake!, announced by stop!
        @stop_announced = Concurrent::Event.new
        @teardown_clock = TeardownClock.new
        @teardown_moment = Concurrent::AtomicReference.new(nil) # see stop_moment
        @stop_abandoned = Concurrent::AtomicBoolean.new(false)
        @intake_closed = Concurrent::AtomicBoolean.new(false) # by close_intake!
        @stop_claimed = Concurrent::Event.new # a reason is set
      end

      # Accepting the run stamps its start in the same step, so whoever sees it
      # accepted sees started_at too.
      def accept_run
        @run_lock.synchronize do
          next false unless @run_state.get.nil?

          @worker_timestamps.stamp!(:started_at)
          @run_thread = Thread.current
          @run_state.set(:accepted)
          true
        end
      end

      def refuse_run
        @run_lock.synchronize { @run_state.compare_and_set(nil, :refused) }.tap { |won| cancel_teardown if won }
      end

      def cancel_teardown = @teardown_clock.cancel!

      # stop_intake!'s claim: stop!'s, unannounced. Refuses a run not yet
      # accepted, or leaves the accepted one owed its announcement. Returns
      # :refused, :owed, or nil when the claim was lost.
      def claim_stop_unannounced(reason)
        @run_lock.synchronize do # deciding the run and the debt together
          next unless claim_reason(reason, report: false) # no report: Multi's own loop claims every child
          next :refused if @run_state.compare_and_set(nil, :refused)

          @announcement_owed.make_true
          :owed
        end
      end

      # An owed announcement, delivered once, by whichever gets here first: the
      # stopping thread's finish_stop!, a kill!, or the worker itself.
      def deliver_owed_announcement = (announce_stop if @announcement_owed.make_false)

      # The worker's own: fired on this thread, unless another thread got there first.
      def announce_stop_here
        deliver_owed_announcement
        announce_stop
      end

      # A worker stopped before its run was accepted fires no moments: its one record.
      def log_stop_before_start
        Logging.info("Stopped #{logged_worker_name} before it started (#{@stop_reason.get})", lifecycle_carrier)
      end

      def declare_unhealthy(error) = claim_stop(:unhealthy, error)

      # Discern a stop reason from an exit error, never fabricated. reason ⊥ error:
      # this names the trigger, the exception rides its own axis. gateway_* groups the
      # engine-driven endings as a filterable family, like sig*.
      def reason_for(error)
        case error
        when Busybee::Worker::Shutdown then :unhealthy
        when Busybee::GRPC::Error then :gateway_error
        else :crash
        end
      end

      # Claim the stop for an error; true if won. A won claim caused the stop:
      # its error is the exit error, raised at loop exit. A lost one met a stop
      # under way: a post-stop error, never raised, reported at T3 and logged,
      # unless already the exit error (a re-raised claim). exit_immediately:
      # raises the fire alarm too, won or lost.
      def claim_stop(reason, error, exit_immediately: false) # rubocop:disable Naming/PredicateMethod
        outcome = synchronize_claim do
          exit_immediately!(reason: reason) if exit_immediately # first: whatever sees the claim sees the alarm
          if claim_reason(reason, report: false)
            record_shutdown_error(error) # before the announcement wakes anyone
            :won
          elsif record_post_stop_error(error)
            :post_stop
          end
        end
        report_stop_claimed if outcome == :won # the effects, after the lock
        announce_stop if outcome == :won
        log_post_stop_error(error) if outcome == :post_stop
        outcome == :won
      end

      # The first is kept for T3; each new one is logged. An error claimed twice
      # in a row (an activation's escalation, then the loop it ends) counts once.
      def record_post_stop_error(error)
        return false if @shutdown_error.equal?(error) || @last_post_stop_error.equal?(error)

        @post_stop_error ||= error
        @last_post_stop_error = error
      end

      # A post-stop error's line: the stop carries on, or, for an error that
      # pulls the fire alarm, the process exits immediately.
      def log_post_stop_error(error)
        reason = @stop_reason.get
        if pulls_fire_alarm?(error)
          Logging.error("Exiting process immediately: unrecoverable error while #{logged_worker_name} " \
                        "was stopping (#{reason})", error: error) # no snapshot: the process may be out of memory
        else
          Logging.warn("Finishing #{logged_worker_name}'s stop (#{reason}) despite an error",
                       worker_status, error: error)
        end
      end

      # Every read and write of the exit and post-stop slots (plain ivars) goes
      # through this: a claim may raise the fire alarm before its record lands.
      def synchronize_claim
        # Subclasses may lock here; the base doesn't, since only its main thread claims.
        yield
      end

      def record_shutdown_error(error) = (@shutdown_error = error if @shutdown_error.nil?)
      def post_stop_error = synchronize_claim { @post_stop_error }

      # Raised once the loop has seen the stop; the claim's lock waits out a
      # record still landing behind it.
      def raise_exit_error
        error = synchronize_claim { @shutdown_error }
        raise error if error
      end

      # The fire alarm (ExitImmediately) is the class's; raising it claims no runner's stop.
      delegate :exit_immediately?, :exit_immediately!, :exit_immediately_reason, to: :class, private: true

      # Never once the busybee command has abandoned this stop: what unwinds then
      # is the command's own exit, already decided.
      def pulls_fire_alarm?(error) = !stop_abandoned? && self.class.pulls_fire_alarm?(error)

      # The reason a runner claims for its own stop on the way out: the fire's,
      # once the process must exit immediately.
      def ending_reason(otherwise: nil) = exit_immediately_reason || otherwise

      # The fetch loops' policy for a wrapped gRPC error, matched by grpc_status
      # whatever class the gateway raised: backpressure backs off so the loop
      # retries; anything else claims the stop, raised if the claim wins.
      def handle_grpc_error(error)
        unless Busybee.backpressure_statuses.include?(error.grpc_status)
          raise error if claim_stop(:gateway_error, error)

          return
        end

        @backpressure_count.increment
        back_off(Busybee::Durations.seconds_from(@runtime_config.backpressure_delay))
      end

      # Waits out backpressure, cut short by a stop's announcement.
      def back_off(seconds) = @stop_announced.wait(seconds)
    end
  end
end
