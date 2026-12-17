# frozen_string_literal: true

require "concurrent"

require "busybee/client"
require "busybee/configure"
require "busybee/durations"
require "busybee/hooks"
require "busybee/logging"
require "busybee/runner/app_boundary"
require "busybee/runner/exit_immediately"
require "busybee/runner/handback"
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
    include Handback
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
    # A stop the busybee command abandoned has no teardown: the process is
    # exiting, and its exit kills this thread wherever it is.
    def run!
      return if stopping?
      return unless start!

      begin
        run_loop
      rescue Exception => e # rubocop:disable Lint/RescueException
        exit_error = e # captured: $! would carry a caller's rescued error
        raise
      ensure
        teardown(exit_error) unless stop_abandoned?
      end
    end

    # Signals graceful shutdown, recording why. Thread-safe: the CLI runs signal
    # handlers on their own thread. The set-once reason is the gate: the call
    # setting it announces, unless another of the worker's threads got there
    # first, or no run was accepted first, when none ever will be.
    def stop!(reason: :signal)
      raise ArgumentError, "stop reason must be a Symbol, got #{reason.class}" unless reason.is_a?(Symbol)
      return unless claim_reason(reason)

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
      deliver_owed_announcement # a stop_intake! no stop! followed
      @stop_announced.set # a teardown waiting on another thread's T1 goes on
    end

    protected

    # A status snapshot for a lifecycle line, unless there is no worker to describe
    # or the process may be out of memory. Multi logs a child's fatal error with it.
    def lifecycle_carrier = (worker_status unless @worker_class.nil? || exit_immediately?)

    class << self
      # Resolves worker mode and returns the matching runner. Mode precedence,
      # lowest first: Busybee.default_worker_mode, the worker DSL's worker_mode,
      # then a RuntimeConfig override (global or per-worker).
      def for(*worker_classes, runtime_config: nil, client: nil)
        runtime_config ||= RuntimeConfig.new
        client ||= Busybee::Client.new

        return Multi.new(worker_classes, runtime_config: runtime_config, client: client) if worker_classes.length > 1

        resolved = runtime_config.resolve_for(worker_classes.first)
        runner_class_for(resolved).new(worker_classes.first, runtime_config: resolved, client: client)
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

    # The fetch/process loop, filling run!'s body between T0 and the ensure.
    def run_loop = raise(NotImplementedError)

    # First step of run!'s ensure, before T2 fires (close-before-fire), so no
    # observer can leave the stream open and wedge shutdown. Streaming overrides;
    # idempotent, and the real close where stop! was never called.
    def cease_intake; end

    # Runs between T2 and T3 on every exit path. Buffering subclasses override to
    # join the pump and hand back jobs still sitting in the buffer.
    def drain_on_shutdown; end

    # Stamp activation, capture source/buffered/worker_class and this worker's
    # resolved fail_job_backoff (so every fail! from here on sends it), fire
    # on_job_activated. A hook declaring the worker down leaves this job in hand
    # and unworked, so it goes back as any job in hand at a stop does, then the
    # escalation carries on.
    #
    # @param source [Symbol] :poll or :stream, the receive path that activated it
    # @param buffered [Boolean] true from buffered call sites, false from direct ones
    def activate_job(job, source:, buffered: false)
      job.timestamps.stamp!(:activated_at)
      job.set_context(source: source, buffered: buffered, worker_class: @worker_class,
                      fail_job_backoff: @runtime_config.fail_job_backoff)
      Logging.debug("Activated #{job.type} job ##{job.key}", job)
      fire_job_hooks(:on_job_activated, job) unless job_hooks_skipped?
    rescue Busybee::Worker::Shutdown => e
      declare_unhealthy(e)
      handle_shutdown_job(job) if take_job(job) # a drain done waiting may have handed it back
      raise
    end

    # Whether the caller is the one to hand job back or buffer it. Always, but
    # Streaming's pump shares its job with a drain that stops waiting for it.
    def take_job(_job) = true # rubocop:disable Naming/PredicateMethod

    # Stamp a fresh Status onto the job, then seed that SAME object for Calls:
    # reading it back off the job rather than passing it twice is what stops a Call
    # correlating to two statuses. Each window re-stamps, so gauges are current.
    def with_fresh_worker_status(job, error: nil, &)
      job.set_context(worker_status: worker_status(error: error))
      Client::Call.with_worker_status(job.worker_status, &)
    end

    # A job hook's firing outside the job's unit of work, in a host-app boundary of its own.
    def fire_job_hooks(type, job, error: nil)
      AppBoundary.around("job.busybee") do
        with_fresh_worker_status(job, error: error) { Hooks.run(type, job, safe: true) }
      end
    end

    # Every run loop's step for an activated job while intake is open: the job's
    # whole unit of work in one host-app boundary, closed by close_execution
    # whatever escapes, except a Shutdown escaping before perform_job began,
    # which hands the job back as activate_job's escalation does, then
    # propagates. The chain always descends, even for a job a hook already
    # resolved: middleware brackets every activated job, and only the innermost
    # gate decides whether work happens.
    def execute_job(job)
      performing = false
      AppBoundary.around("job.busybee") do
        with_fresh_worker_status(job) do
          Hooks.run_chain(:around_job_execution, job, safe: true) do
            warn_of_late_start(job)
            performing = true
            @worker_class.perform_job(job) # seeds its own job carrier (Call.with_job) for perform
          end
        rescue Exception => e # rubocop:disable Lint/RescueException
          error = e
          raise
        ensure
          close_execution(job, error) unless unstarted_at_shutdown?(job, error, performing)
        end
      end
    rescue Busybee::Worker::Shutdown => e
      hand_back_unstarted(job, e) if unstarted_at_shutdown?(job, e, performing)
      raise
    end

    # execute_job's ensure, inside the job's boundary; error is what the job's
    # unit of work raised, if anything.
    def close_execution(job, error)
      exit_immediately!(reason: reason_for(error)) if error && pulls_fire_alarm?(error) # the first point it passes
      job.timestamps.stamp!(:executed_at)
      @total_job_count.increment
      @failed_job_count.increment if job.failed?
      # re-stamped, so the final activation stays observable and its gauges read as of completion
      with_fresh_worker_status(job) { Hooks.run(:on_job_executed, job, safe: true) } unless job_hooks_skipped?
    end

    # execute_job's, as a job starts: one that waited out its lease, in the buffer
    # or behind its batch, still runs, and this line tells the operator the worker
    # fell behind. Our own clock from arrival, so it may read short by the job's transit.
    def warn_of_late_start(job)
      timeout_ms = Durations.milliseconds_from(@runtime_config.job_timeout)
      late_ms = ((monotonic_now - job.timestamps._waiting_since) * 1000) - timeout_ms
      return unless late_ms.positive?

      Logging.warn("Starting #{job.type} job ##{job.key} #{late_ms.round} ms past its #{timeout_ms} ms " \
                   "job_timeout", job)
    end

    def monotonic_now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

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
