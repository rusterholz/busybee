# frozen_string_literal: true

require "concurrent"

require "busybee/cli/abort_stop"
require "busybee/cli/watchdog"
require "busybee/durations"
require "busybee/logging"
require "busybee/runner"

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

      # CLI#run's core, on the run's thread: the runner's run, then claim_exit,
      # racing the watchdog and any forced exit to end the process.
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

      # The run's thread claims the exiting flag as its run ends. Winning, it
      # disarms the watchdog; losing, it ends as the winner decided: with the
      # watchdog's AbortStop, or in a forced exit.
      def claim_exit(unwinding)
        unless @exiting.make_true
          return if unwinding.is_a?(AbortStop) # already unwinding with it

          abandoned = @abandoned.value(FORCED_EXIT_WAIT_SECONDS)
          abandoned ? raise(abandoned) : sleep # again, if a hook swallowed it; or await the forced exit!
        end

        @watchdog.disarm!
        report_abandoned_stops # any hook its stop leaves running
      end

      # The watchdog's expiry, unless the run's thread claimed the exit first:
      # gives up every runner's stop, says where each was, and raises AbortStop,
      # with the stop reason's status, into the run's thread, for CLI.main to
      # exit with, at_exit handlers included. Under CLI.main, exit! follows if
      # that thread hasn't left within its wait.
      def abandon_stop
        return unless @exiting.make_true

        @runner.abandon_stop! # no runner runs more of its stop
        alarm = exit_immediately_reason
        report_abandoned_stops(always: true)
        print_stop_error
        Logging.error("Exiting process immediately due to #{alarm}") if alarm
        abandoned = AbortStop.new(exit_status_after_abandoning(alarm))
        @run_thread.raise(abandoned) # must raise before publishing, or the thread could take it twice
        @abandoned.set(abandoned) # for claim_exit to re-raise, if a hook swallowed it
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

      # abandon_stop's: the error the abandoned stop was ending on, to stderr as
      # Ruby prints an uncaught one, since the exit replaces it.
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

      # A later signal's: claims the exiting flag, kills the runner, and exits 1,
      # whatever the kill does, within a bounded wait.
      def force_exit
        @exiting.make_true
        Thread.new { @runner.kill! }.join(FORCED_EXIT_WAIT_SECONDS) # can hang or fail in on_worker_stop_requested
      ensure
        exit!(1)
      end

      # Traps STOP_SIGNALS for handle_signal, each signal handled on a thread of
      # its own while the trap returns at once; join_signal_threads waits on them.
      def setup_signal_handlers!
        @signal_threads = []
        STOP_SIGNALS.each do |signal|
          trap(signal) do # on the main thread, atop whatever it interrupted, even a write holding the logger's lock
            # takes interrupts as usual, not the write's inherited deferral, so the process's exit can end it
            @signal_threads << Thread.new { Thread.handle_interrupt(Object => :immediate) { handle_signal(signal) } }
          end
        end
      end

      # Lets a stop announcement still running on a signal's thread finish
      # before the exit, which would kill it: until the teardown deadline, or
      # not at all once the process must exit immediately. Either way, re-raises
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
