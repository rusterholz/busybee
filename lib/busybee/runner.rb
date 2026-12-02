# frozen_string_literal: true

require "concurrent"

require "busybee/client"
require "busybee/configure"
require "busybee/hooks"
require "busybee/logging"
require "busybee/runner/exit_immediately"
require "busybee/runner/stopping"
require "busybee/runner/teardown"
require "busybee/runtime_config"
require "busybee/worker/shutdown"
require "busybee/worker/status"

module Busybee
  # Base class for all runner types: the shared lifecycle, the Runner.for factory,
  # and #run! as a template method (started → loop → stopping → drain → shutdown)
  # that subclasses fill via #run_loop and optionally #drain_on_shutdown. Multi
  # overrides #run!: it manages child runners rather than being a worker.
  class Runner
    extend ExitImmediately
    include Stopping
    include Teardown

    # teardown_clock: the deadline the teardown and the busybee command share.
    attr_reader :worker_class, :teardown_clock

    def initialize(worker_class = nil, runtime_config: nil, client: nil)
      @worker_class = worker_class
      @runtime_config = runtime_config
      @client = client || Busybee::Client.new
      @worker_timestamps = Worker::Timestamps.new
      @total_job_count = Concurrent::AtomicFixnum.new(0)
      @failed_job_count = Concurrent::AtomicFixnum.new(0)
      @backpressure_count = Concurrent::AtomicFixnum.new(0)
      @teardown_error = Concurrent::AtomicReference.new(nil)
      initialize_stop_state
    end

    # Blocks until stopped or until #run_loop raises; the teardown then runs on every
    # exit path, on the runner thread, T0's escalation included. Fires T0 here and
    # T2/T3 in the teardown, each with a fresh Worker::Status; T1 fires from
    # announce_stop. One-shot: start!'s compare-and-set reports whether this call
    # won, so any later run!, during the run or after it, is a no-op and fires nothing.
    # The exit error is captured, never read off $!, which a caller's rescue fills.
    # A stop the busybee command abandoned has no teardown: the process is
    # exiting, and its exit kills this thread wherever it is.
    def run!
      return if stopping?
      return unless start!

      begin
        run_loop
      rescue Exception => e # rubocop:disable Lint/RescueException
        exit_error = e
        raise
      ensure
        teardown(exit_error) unless stop_abandoned?
      end
    end

    # Signals graceful shutdown, recording why. Thread-safe: the CLI runs signal
    # handlers on their own thread. The set-once reason is the gate: only the call
    # setting it announces, unless no run was accepted first, when none ever will be.
    def stop!(reason: :signal)
      raise ArgumentError, "stop reason must be a Symbol, got #{reason.class}" unless reason.is_a?(Symbol)
      return unless @stop_reason.compare_and_set(nil, reason)

      refuse_run ? log_stop_before_start : announce_stop
    end

    # True once a stop has begun, or once the process must exit immediately,
    # which may come before this runner has a reason; stop_reason waits for one.
    def stopping? = !@stop_reason.get.nil? || exit_immediately?
    def stop_reason = @stop_reason.get
    def running? = @run_state.get == :accepted

    # Force shutdown: the fire alarm, then a stop. Multi overrides to also kill the
    # pool. Parameterized: a hard teardown is not always operator-initiated.
    def kill!(reason: :kill)
      exit_immediately!(reason: reason)
      stop!(reason: reason)
      settle_owed_announcement(deliver: true) # a stop_intake! no stop! followed
      @stop_announced.set # a teardown waiting on another thread's T1 goes on
    end

    class << self
      # Resolves worker mode and returns the matching runner. Mode precedence,
      # lowest first: Busybee.default_worker_mode, the worker DSL's worker_mode,
      # then a RuntimeConfig override (global or per-worker).
      def for(*worker_classes, runtime_config: nil, client: nil)
        runtime_config ||= RuntimeConfig.new
        client ||= Busybee::Client.new

        if worker_classes.length > 1
          Multi.new(worker_classes, runtime_config: runtime_config, client: client)
        else
          resolved = runtime_config.resolve_for(worker_classes.first)
          runner_class_for(resolved).new(worker_classes.first, runtime_config: resolved, client: client)
        end
      end

      private

      def runner_class_for(resolved_config)
        case resolved_config.worker_mode
        when :polling then Polling
        when :streaming then Streaming
        when :hybrid then Hybrid
        else
          raise ArgumentError, "Invalid worker mode: #{resolved_config.worker_mode.inspect}. " \
                               "Valid: #{Configure::VALID_WORKER_MODES.map(&:inspect).join(', ')}"
        end
      end
    end

    private

    # T0: try to begin the run. Accepting it is the single-entry gate, contended
    # by stop!: lose it, to an earlier start! or to a stop claimed first, and
    # start! returns false BEFORE stamping or firing.
    def start! # rubocop:disable Naming/PredicateMethod
      return false unless accept_run
      return false unless fire_worker_started

      Logging.info("Started #{logged_worker_name} (#{[worker_mode, "job type #{logged_job_type}"].compact.join(', ')})",
                   lifecycle_carrier)
      true
    end

    # A fresh point-in-time snapshot: the carrier worker hooks receive and job
    # context carries. The set-once reason means every snapshot agrees.
    def worker_status(error: nil)
      Worker::Status.new(
        worker_class: @worker_class,
        worker_mode: worker_mode,
        timestamps: @worker_timestamps,
        total_job_count: @total_job_count.value,
        failed_job_count: @failed_job_count.value,
        backpressure_count: @backpressure_count.value,
        current_buffer_size: current_buffer_size,
        peak_buffer_size: peak_buffer_size,
        reason: @stop_reason.get,
        error: error
      )
    end

    def worker_mode = @runtime_config&.worker_mode
    def logged_worker_name = @worker_class&.name || "(anonymous worker)"
    def logged_job_type = @worker_class&.configuration&.job_type

    # A status snapshot for a lifecycle line, unless there is no worker to describe
    # or the process may be out of memory.
    def lifecycle_carrier = (worker_status unless @worker_class.nil? || exit_immediately?)

    # The fetch/process loop, filling run!'s body between T0 and the ensure.
    def run_loop = raise(NotImplementedError)

    # First step of run!'s ensure, before T2 fires (close-before-fire), so no
    # observer can leave the stream open and wedge shutdown. Streaming overrides;
    # idempotent, and the real close where stop! was never called.
    def cease_intake; end

    # Runs between T2 and T3 on every exit path. Buffering subclasses override to
    # join the pump and hand back jobs still sitting in the buffer.
    def drain_on_shutdown; end

    # Hand a job back unworked, then say so however the handback went, unless the
    # process must exit immediately. Worker-lifecycle work, so a failure rides the
    # worker carrier; the job did nothing, reports nothing. An unrecoverable error
    # says so, then propagates from wherever the handback runs.
    def handle_shutdown_job(job)
      return if job_hooks_skipped?

      error = hand_back(job)
      with_fresh_worker_status(job, error: error) { Hooks.run(:on_job_not_executed, job, safe: true) }
    rescue Busybee::Worker::Shutdown => e
      declare_unhealthy(e) # a stop is already under way: post-stop, and the handbacks carry on
    rescue Exception => e # rubocop:disable Lint/RescueException
      exit_immediately!(reason: reason_for(e)) if pulls_fire_alarm?(e)
      raise
    end

    # The wire call, with no deadline of its own, so the teardown's clock stands
    # still for it; a failure it can recover from, or a call hook's Shutdown in a
    # stop already under way, is the handback's error to report.
    def hand_back(job)
      @teardown_clock.pause { with_fresh_worker_status(job) { return_job_unworked(job) } }
      Logging.info("Handed back #{job.type} job ##{job.key}, #{logged_worker_name} shutting down " \
                   "(#{@stop_reason.get})", job)
      nil
    rescue Busybee::Worker::Shutdown, *RECOVERABLE_ERRORS => e
      Logging.warn("Failed to hand #{job.type} job ##{job.key} back during shutdown", job, error: e)
      e
    end

    # Calls Client#fail_job directly: a handback is not a failure, so nothing is
    # resolved and status stays :ready, never the :failed of a job that ran and lost.
    def return_job_unworked(job)
      Client::Call.with_job(job) do
        @client.fail_job(job.key, "Worker shutting down",
                         retries: job.retries, backoff: @runtime_config.fail_job_backoff)
      end
    end

    # Stamp activation, capture source/buffered/worker_class, fire on_job_activated.
    # A hook declaring the worker down leaves this job in hand and unworked, so it
    # goes back as any job in hand at a stop does, then the escalation carries on.
    #
    # @param source [Symbol] :poll or :stream, the receive path that activated it
    # @param buffered [Boolean] true from buffered call sites, false from direct ones
    def activate_job(job, source:, buffered: false)
      job.timestamps.stamp!(:activated_at)
      job.set_context(source: source, buffered: buffered, worker_class: @worker_class)
      Logging.debug("Activated #{job.type} job ##{job.key}", job)
      with_fresh_worker_status(job) { Hooks.run(:on_job_activated, job, safe: true) } unless job_hooks_skipped?
    rescue Busybee::Worker::Shutdown => e
      declare_unhealthy(e)
      handle_shutdown_job(job)
      raise
    end

    # Stamp a fresh Status onto the job, then seed that SAME object for Calls:
    # reading it back off the job rather than passing it twice is what stops a Call
    # correlating to two statuses. Each window re-stamps, so gauges are current.
    def with_fresh_worker_status(job, error: nil, &)
      job.set_context(worker_status: worker_status(error: error))
      Client::Call.with_worker_status(job.worker_status, &)
    end

    # perform_job inside the around_job_execution chain; the ensure then stamps
    # executed_at and fires on_job_executed. The chain always descends, even for a
    # job a hook already resolved: middleware brackets every activated job, and
    # only the innermost gate decides whether work happens. The ensure runs even
    # under run_chain's Shutdown re-raise, and re-stamps, so the final activation
    # stays observable and its gauges read as of completion.
    def execute_job(job)
      with_fresh_worker_status(job) do
        Hooks.run_chain(:around_job_execution, job, safe: true) do
          @worker_class.perform_job(job) # seeds its own job carrier (Call.with_job) for perform
        end
      rescue Exception => e # rubocop:disable Lint/RescueException
        error = e
        raise
      ensure
        exit_immediately!(reason: reason_for(error)) if error && pulls_fire_alarm?(error) # the first point it passes
        job.timestamps.stamp!(:executed_at)
        @total_job_count.increment
        @failed_job_count.increment if job.failed?
        with_fresh_worker_status(job) { Hooks.run(:on_job_executed, job, safe: true) } unless job_hooks_skipped?
      end
    end

    # Buffer depth and its lifetime high-water mark, or nil where there is no
    # buffer (Polling). Buffering subclasses override; both feed Worker::Status.
    def current_buffer_size = nil
    def peak_buffer_size = nil
  end
end

# Direct subclasses load after the class body; each requires this file back.
# Hybrid rides at the bottom of streaming.rb, since it subclasses Streaming.
require "busybee/runner/multi"
require "busybee/runner/polling"
require "busybee/runner/streaming"
