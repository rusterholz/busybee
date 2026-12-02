# frozen_string_literal: true

require "concurrent"

require "busybee/cli/watchdog"
require "busybee/durations"
require "busybee/logging"
require "busybee/runner"
require "busybee/runner/stop_abandoned"

module Busybee
  class CLI
    # How the busybee command stops: the signals it handles, the second signal's
    # forced exit, and the end of a stop, by the run's own thread or, past the
    # teardown deadline, by the watchdog.
    module Stopping
      # Stop reasons that exit 0; every other exits 1.
      CLEAN_EXIT_REASONS = %i[sigint sigterm sigquit gateway_closed].freeze
      # How long a forced exit waits: on a second signal's kill, or on the run's
      # thread after the watchdog has told it to exit.
      FORCED_EXIT_WAIT_SECONDS = 5
      private_constant :CLEAN_EXIT_REASONS, :FORCED_EXIT_WAIT_SECONDS

      private

      # The run's thread and the watchdog race to end the process, whichever
      # claims @exiting first; a second signal's forced exit claims it too.
      def run_to_exit
        @runner.run!
      rescue Exception => e # rubocop:disable Lint/RescueException
        unwinding = e
        raise
      ensure
        begin
          join_signal_threads unless @exiting.true?
        ensure
          claim_exit(unwinding)
        end
      end

      # The winner here names any hook its stop leaves running. The loser, unless
      # already unwinding with the watchdog's StopAbandoned, raises it (again,
      # if a hook swallowed it), or waits for a forced exit's.
      def claim_exit(unwinding)
        unless @exiting.make_true
          return if unwinding.is_a?(Runner::StopAbandoned)

          abandoned = @abandoned.value(FORCED_EXIT_WAIT_SECONDS)
          abandoned ? raise(abandoned) : sleep
        end

        @watchdog.disarm!
        report_abandoned_stops
      end

      # The watchdog's expiry: no runner runs more of its stop, then StopAbandoned,
      # with the stop reason's status, into the run's own thread, for CLI.main to
      # exit with, running at_exit handlers; under CLI.main, exit! regardless once
      # that thread has had its wait. Raised before it is published, so the run's
      # thread never raises it a second time.
      def abandon_stop
        return unless @exiting.make_true

        @runner.abandon_stop!
        alarm = exit_immediately_reason
        report_abandoned_stops(always: true)
        print_stop_error
        Logging.error("Exiting process immediately due to #{alarm}") if alarm
        abandoned = Runner::StopAbandoned.new(exit_status_after_abandoning(alarm))
        @run_thread.raise(abandoned)
        @abandoned.set(abandoned)
        exit!(abandoned.status) if @owns_process && !@run_left.wait(FORCED_EXIT_WAIT_SECONDS)
      end

      # 0 only when every reason given, the process's and each worker's, exits 0.
      def exit_status_after_abandoning(alarm)
        reasons = [@runner, *watched_runners].filter_map(&:stop_reason)
        alarm || reasons.empty? || (reasons - CLEAN_EXIT_REASONS).any? ? 1 : 0
      end

      # One line per worker whose stop is still running, or, always:, for the last
      # to begin its teardown when none says where it is.
      def report_abandoned_stops(always: false)
        stuck = watched_runners.select(&:stop_moment)
        stuck = watched_runners.select { |runner| runner.teardown_clock.started? }.last(1) if stuck.empty? && always
        stuck.each { |runner| log_abandoned_stop(runner) }
      end

      def log_abandoned_stop(runner)
        moment = runner.stop_moment
        Logging.warn("Abandoning #{runner.worker_class&.name || '(anonymous worker)'}'s stop (#{runner.stop_reason}) " \
                     "after #{runner.teardown_clock.elapsed_ms} ms#{", still in #{moment}" if moment}")
      end

      # The exit replaces the error a stop was ending on, which Ruby would have
      # printed, so it goes to stderr here as an uncaught one would.
      def print_stop_error
        error = watched_runners.filter_map(&:exit_error).first
        $stderr.write(error.full_message(highlight: false)) if error
      end

      def watched_runners = @runner.is_a?(Runner::Multi) ? @runner.runners : [@runner]

      # The first signal stops; any later one forces. The CLI's own set-once flag
      # decides, since a runner's stopping? can lag a stop still under way.
      def handle_signal(signal)
        return @runner.stop!(reason: :"sig#{signal.downcase}") if @signalled.make_true

        force_exit
      end

      # A kill's own stop can reach a worker not yet stopped and hang or fail in its
      # on_worker_stop_requested, so it gets a bounded wait, then the exit regardless.
      def force_exit
        @exiting.make_true
        Thread.new { @runner.kill! }.join(FORCED_EXIT_WAIT_SECONDS)
      ensure
        exit!(1)
      end

      # The trap runs on the main thread, on top of whatever it interrupted, a
      # write holding the logger's lock included; so the handling happens on a
      # thread of its own, and the trap returns without waiting for it. That
      # thread takes interrupts as usual, not the interrupted write's deferral
      # it would otherwise inherit, so the process's exit can still end it.
      def setup_signal_handlers!
        @signal_threads = []
        STOP_SIGNALS.each do |signal|
          trap(signal) do
            @signal_threads << Thread.new { Thread.handle_interrupt(Object => :immediate) { handle_signal(signal) } }
          end
        end
      end

      # Ruby kills unjoined threads at exit, so a stop announcement still running
      # on a signal's thread is waited for, until the teardown deadline, or not at
      # all once the process must exit immediately. Either way, joining re-raises
      # the error a thread already died of.
      def join_signal_threads
        @signal_threads&.each { |thread| thread.join(exit_immediately? ? 0 : stop_seconds_left) }
      end

      def stop_seconds_left
        watched_runners.filter_map { |runner| runner.teardown_clock.remaining }.max ||
          Busybee::Durations.seconds_from(Busybee.shutdown_wait_timeout)
      end
    end
  end
end
