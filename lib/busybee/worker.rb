# frozen_string_literal: true

require "active_support/core_ext/module/delegation"

require "busybee/client/call"
require "busybee/hooks"
require "busybee/logging"
require "busybee/worker/configuration"
require "busybee/worker/contract"
require "busybee/worker/dsl"
require "busybee/worker/shutdown"
require "busybee/worker/status"
require "busybee/worker/timestamps"
require "busybee/worker/whereabouts"

module Busybee
  # Base class for defining job workers.
  #
  # Subclass and implement `perform` to handle jobs from the workflow engine.
  # Runners call `perform_job(job)` as the entry point (internal use only).
  #
  # @example Minimal worker
  #   class ProcessOrderWorker < Busybee::Worker
  #     job_type "process-order"
  #
  #     def perform
  #       order = Order.find(variables[:order_id])
  #       order.process!
  #       complete!(status: order.status)
  #     end
  #   end
  #
  class Worker
    extend DSL
    extend Contract

    attr_reader :job

    delegate :variables, :headers, :client, :fail!, :throw_bpmn_error!,
             :update_retries, :update_timeout, :update_priority, to: :job

    # Container identity (Busybee.worker_name), not the per-job worker instance.
    # Explicit identity for metrics/registries.
    delegate :worker_name, to: :Busybee

    # Not a delegate: an instance built outside perform_job is not attached to
    # its job, so Job#complete! would find no contract to check. Validating
    # against our own class covers that path; the two overlap harmlessly.
    def complete!(vars = {})
      self.class.validate_required_outputs!(vars)
      self.class.validate_undeclared_outputs!(vars)
      job.complete!(vars)
    end

    def initialize(job)
      @job = job
    end

    def perform = raise(NotImplementedError, "#{self.class.name || self.class.inspect} must implement `perform`")

    class << self
      # Entry point called by Runners: instantiates the worker, validates inputs,
      # calls perform, and applies auto-complete, auto-fail and shutdown. Returning
      # means the job was handled; raising Shutdown, that the worker is unhealthy.
      #
      # @param job [Busybee::Job] An activated job from the workflow engine
      # @return [Object] around_job_execution's perform.call value. job.result as it
      #   stood before auto-complete (perform's Hash or complete!'s vars, from perform
      #   or a hook, a frozen HashWithIndifferentAccess), nil when no Hash was recorded
      #   by then; with complete_job_on_success off, perform's own return, whatever it
      #   is, once perform ran. nil when an error reached perform_and_resolve's rescue
      #   or after_perform's; a failed auto-complete call is logged, not raised
      # @raise [Busybee::Worker::Shutdown] if a shutdown_on exception is caught
      def perform_job(job)
        Client::Call.with_job(job) do # job window spans the whole chain: hooks, perform, autofail all fold it
          run_perform_envelope(job)
        rescue StandardError => e # after_perform's; a Shutdown passes
          handle_perform_exception(job, e)
        end
      end

      private

      # perform_job's body: perform plus its automatic resolution, then
      # after_perform, which sees the outcome on the carrier and propagates like
      # the rest of the triple. A thread being killed (the process exiting past
      # an abandoned stop, or a forced stop) fires none.
      def run_perform_envelope(job)
        unwinding = nil
        perform_and_resolve(job)
      rescue Exception => e # rubocop:disable Lint/RescueException
        unwinding = e # captured: $! would carry an enclosing rescue's error
        raise
      ensure
        fire_after_perform(job, unwinding: unwinding) if job.timestamps.perform_started_at && !being_killed?
      end

      def being_killed? = Thread.current.status == "aborting"

      # perform and its automatic resolution: auto-complete on success, or, on
      # perform's error, handle_perform_exception's auto-fail and escalation.
      # Both run past perform's rescue, so nothing they raise takes perform's
      # error as its cause.
      def perform_and_resolve(job)
        job.timestamps.stamp!(:execution_started_at)
        instance = new(job)
        job.set_context(worker: instance)
        perform_error = nil
        begin
          result = run_hooked_perform(instance) { |e| perform_error = e }
        rescue StandardError, Shutdown => e
          error = e
        end
        if error # the job's own error first: perform's, behind a hook's stop
          ignored = Shutdown.unwrap(perform_error || error)
          level = perform_error && settled_after_perform?(job) ? :info : :warn
          return handle_perform_exception(job, error, outcome: job.error || ignored, ignored: ignored, level: level)
        end

        complete_automatically(job, result, configuration) # its failure never fails the job
        result
      end

      # Whether the job was resolved after perform finished: before automatic
      # resolution, only post-yield around_perform middleware can have done that.
      def settled_after_perform?(job)
        finished = job.timestamps.perform_finished_at(:monotonic)
        finished && job.resolved? && job.timestamps.resolved_at(:monotonic) > finished
      end

      # Fires after_perform, whose error or Shutdown propagates; behind anything
      # already unwinding (a Shutdown, or an error that pulls the fire alarm),
      # it is logged instead, and the first carries on.
      def fire_after_perform(job, unwinding:)
        Hooks.run(:after_perform, job)
      rescue StandardError, Shutdown => e
        raise unless unwinding

        Hooks.log_swallowed_error(e, job)
      end

      # An error out of the perform envelope: its outcome (the error the job
      # fails with) is recorded first, so after_perform sees it on the job even
      # when autofail never runs because the job had already resolved (fail!'s
      # own capture otherwise no-ops); the exception itself is what escalates.
      # On a settled job, the ignored error is logged at the given level.
      def handle_perform_exception(job, exception, outcome: Shutdown.unwrap(exception), ignored: outcome, level: :warn)
        job._record_error(outcome)
        job.ready? ? attempt_auto_fail(job, outcome) : log_post_resolution_error(job, ignored, level: level)
        escalate_unhealthy(exception)
      end

      # perform_and_resolve's usercode stage: input validation, then the perform
      # hooks around perform. Each step runs only while the job is unresolved,
      # so a hook that resolves it stops everything after it; the system
      # lifecycle hooks observe a job that never got this far.
      #
      # @yieldparam error [Exception] perform's own error, as the around_perform core raised it
      # @return [Object] perform_job's value: the job's result as it stood before
      #   auto-complete, or, with auto-complete off, what around_perform's perform.call returned
      def run_hooked_perform(instance, &)
        job = instance.job
        validate_inputs!(instance, configuration) if job.ready?
        hooks_skipped, core_value = run_perform_hooks(instance, &)
        log_short_circuit(job, hooks_skipped: hooks_skipped)
        configuration.complete_job_on_success ? job.result : core_value # read before auto-complete records its vars
      end

      # before_perform, then the around_perform chain with perform at its core,
      # each entered only on a job still unresolved.
      #
      # @return [Array(Boolean, Object)] whether a matching before_perform or
      #   around_perform hook stood down because the job was resolved before it,
      #   and the core's value (perform.call's), else the job's result
      def run_perform_hooks(instance, &)
        job = instance.job
        skipped = job.ready? ? Hooks.run(:before_perform, job).positive? : Hooks.would_fire?(:before_perform, job)
        return [skipped || Hooks.would_fire?(:around_perform, job), job.result] unless job.ready?

        [false, run_around_perform(instance, &)]
      end

      # The around_perform chain, returning its core's value (run_chain returns
      # nil) and yielding its core's error. That error stays the job's outcome
      # when a hook's stop or fire alarm leaves the chain instead, so it goes
      # on the job first.
      def run_around_perform(instance)
        core_value = core_error = nil
        Hooks.run_chain(:around_perform, instance.job) do
          core_value = record_perform(instance)
        rescue Exception => e # rubocop:disable Lint/RescueException
          yield(core_error = e)
          raise
        end
        core_value
      rescue Exception => e # rubocop:disable Lint/RescueException
        instance.job._record_error(Shutdown.unwrap(core_error)) if core_error && !e.equal?(core_error)
        raise
      end

      # The info line for a job a hook resolved before perform was attempted,
      # naming whether perform hooks stood down with it. run_hooked_perform's
      # non-raising end is the one place every such job passes; an invalid job
      # leaves by MissingInput instead.
      def log_short_circuit(job, hooks_skipped:)
        return unless job.resolved? && job.timestamps.perform_started_at.nil?

        hooks = " and one or more perform hooks" if hooks_skipped || Hooks.would_fire?(:after_perform, job)
        Logging.info("Skipping perform#{hooks} for #{job.type} job ##{job.key}, already resolved by a hook", job)
      end

      # The around_perform core, whose value perform.call hands every hook: the job's
      # result, or, with auto-complete off, perform's own return once it ran. Raises
      # an output contract violation as perform's own error, unwinding middleware.
      def record_perform(instance)
        job = instance.job
        return job.result unless job.ready?

        value = timed_perform(instance)
        return value unless configuration.complete_job_on_success # so complete! sends its own vars

        job._record_result(value)
        job.result.tap { |result| validate_completion!(job, result, configuration) } # recorded first, for after_perform
      end

      def timed_perform(instance)
        instance.job.timestamps.stamp!(:perform_started_at)
        begin
          instance.perform
        ensure
          instance.job.timestamps.stamp!(:perform_finished_at)
        end
      end

      # Auto-complete's output check, at the around_perform core: a violation is
      # perform's own error, raised through the middleware, and fails the job.
      def validate_completion!(job, result, config)
        return unless auto_completes?(job, config)

        validate_required_outputs!(completion_vars(result), config)
        validate_undeclared_outputs!(completion_vars(result), config)
      end

      # Auto-complete, for a job perform left ready. A failed complete! leaves
      # the job to time out: logged, or, for a Shutdown or a shutdown_on match,
      # the worker stops.
      def complete_automatically(job, result, config)
        return unless auto_completes?(job, config)

        job.complete!(completion_vars(result))
      rescue StandardError, Shutdown => e
        job._record_error(Shutdown.unwrap(e)) # on the error axis, so after_perform and on_job_executed see why
        escalate_unhealthy(e)
        Logging.warn("Failed to complete #{job.type} job ##{job.key}, #{Whereabouts.of(job, e)}", job, error: e)
      end

      def auto_completes?(job, config) = config.complete_job_on_success && job.ready?
      def completion_vars(result) = result.is_a?(Hash) ? result : {}

      # The one escalation for a job's error, from perform (handle_perform_exception)
      # or a failed resolution call (complete_automatically, attempt_auto_fail):
      # a Shutdown re-raises, a shutdown_on match raises one, anything else returns.
      def escalate_unhealthy(error)
        raise error if error.is_a?(Shutdown)
        raise Shutdown.new(worker_class: self), cause: error if Shutdown.triggered_by?(error, self)
      end

      # The line for an error arriving on a job already settled: info when
      # middleware rescued perform's own error and settled the job itself, the
      # supported pattern; warn otherwise, as for a hook's own error.
      def log_post_resolution_error(job, error, level:)
        suffix = error.backtrace&.first&.then { |location| ", at #{location}" }
        Logging.public_send(level, "Ignoring error from #{job.type} job ##{job.key}, already #{job.status}#{suffix}",
                            job, error: error)
      end

      # With the job's own backoff: the runner's resolved fail_job_backoff.
      def attempt_auto_fail(job, error)
        job.fail!(Shutdown.unwrap(error))
      rescue StandardError => e
        escalate_unhealthy(e)
        Logging.warn("Failed to fail #{job.type} job ##{job.key}, #{Whereabouts.of(job, e)}", job, error: e)
      end
    end
  end
end
