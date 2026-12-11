# frozen_string_literal: true

require "active_support/core_ext/module/delegation"

require "busybee/client/call"
require "busybee/error"
require "busybee/hooks"
require "busybee/logging"
require "busybee/worker/configuration"
require "busybee/worker/dsl"
require "busybee/worker/shutdown"
require "busybee/worker/status"
require "busybee/worker/timestamps"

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

    def perform
      raise NotImplementedError, "#{self.class.name} must implement `perform`"
    end

    class << self
      # Entry point called by Runners: instantiates the worker, validates inputs,
      # calls perform, and applies auto-complete, auto-fail and shutdown. Returning
      # means the job was handled; raising Shutdown, that the worker is unhealthy.
      #
      # @param job [Busybee::Job] An activated job from the workflow engine
      # @return [Hash, nil] job.result as it stood before auto-complete (perform's
      #   Hash or complete!'s vars, from perform or a hook, a frozen
      #   HashWithIndifferentAccess). nil when no Hash was recorded by then, or when
      #   an error reached perform_and_resolve's rescue or after_perform's; a failed
      #   auto-complete call is logged, not raised
      # @raise [Busybee::Worker::Shutdown] if a shutdown_on exception is caught
      def perform_job(job)
        Client::Call.with_job(job) do # job window spans the whole chain: hooks, perform, autofail all fold it
          run_perform_envelope(job)
        rescue StandardError => e # after_perform's; a Shutdown passes
          handle_perform_exception(job, e)
        end
      end

      # Validate that `result` includes every output declared `required: true`.
      # Used by both auto-complete (perform_job's success path) and the
      # instance #complete! method.
      #
      # @raise [Busybee::MissingOutput] if any required output is missing
      def validate_required_outputs!(result, config = configuration)
        missing = config.outputs.select(&:required).reject { |o| result.key?(o.name) || result.key?(o.name.to_s) }
        return if missing.empty?

        names = missing.map { |o| ":#{o.name}" }.join(", ")
        raise Busybee::MissingOutput, "Missing required outputs for #{config.job_type} worker: #{names}"
      end

      # Validate that `result` includes no keys beyond the declared outputs,
      # when `strict_outputs` is enabled. Used by both auto-complete and the
      # instance #complete! method.
      #
      # @raise [Busybee::UndeclaredOutput] if any undeclared output is present
      def validate_undeclared_outputs!(result, config = configuration)
        return unless config.strict_outputs?

        declared = config.outputs.flat_map { |o| [o.name, o.name.to_s] }
        undeclared = result.keys.reject { |k| declared.include?(k) }
        return if undeclared.empty?

        names = undeclared.map { |k| ":#{k}" }.join(", ")
        raise Busybee::UndeclaredOutput, "Undeclared outputs for #{config.job_type} worker: #{names}. " \
                                         "Declare with `output :name` or set `strict_outputs false`"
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
        begin
          result = run_hooked_perform(instance)
        rescue StandardError, Shutdown => e
          error = e
        end
        return handle_perform_exception(job, error) if error

        complete_automatically(job, result, configuration) # its failure never fails the job
        result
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

      # Records the error first, so after_perform sees it on the job even when
      # autofail never runs because the job had already resolved (fail!'s own
      # capture otherwise no-ops).
      def handle_perform_exception(job, exception)
        job._record_error(Shutdown.unwrap(exception))
        handle_failure(job, exception, configuration)
        raise exception if exception.is_a?(Shutdown)
        raise Shutdown.new(worker_class: self), cause: exception if Shutdown.triggered_by?(exception, self)
      end

      # Per-line-item gating: every step asks whether work is still on the table
      # at the moment it arrives, not once on the way in. A hook that resolves
      # the job therefore stops everything downstream of it, including the
      # middleware that would otherwise wrap work no longer going to happen.
      # The perform-like moments fire exactly when perform is attempted; an
      # invalid job and a short-circuited one both skip the lot, and the system
      # lifecycle hooks carry the observation instead.
      def run_hooked_perform(instance)
        job = instance.job
        validate_inputs!(instance, configuration) if job.ready?
        Hooks.run(:before_perform, job) if job.ready?
        Hooks.run_chain(:around_perform, job) { record_perform(instance) } if job.ready?
        result = job.result # before auto-complete records its own vars
        log_short_circuit(job)
        validate_completion!(job, result, configuration)
        result
      end

      # A hook resolved the job before perform could run. Reported here, not at
      # a gate: skipping the around_perform chain skips perform's own gate, so no
      # gate sees every short-circuit. An invalid job leaves raising MissingInput,
      # so this non-raising path sees only the deliberate ones.
      def log_short_circuit(job)
        return unless job.resolved? && job.timestamps.perform_started_at.nil?

        Logging.info("Skipping perform for #{job.type} job ##{job.key}, already resolved by a hook", job)
      end

      # The around_perform core: perform.call hands every hook the job's result.
      def record_perform(instance)
        job = instance.job
        job._record_result(timed_perform(instance)) if job.ready?
        job.result
      end

      def timed_perform(instance)
        instance.job.timestamps.stamp!(:perform_started_at)
        begin
          instance.perform
        ensure
          instance.job.timestamps.stamp!(:perform_finished_at)
        end
      end

      def validate_inputs!(instance, config)
        missing = config.inputs.select(&:required).reject { |input| input_present?(instance, input) }
        return if missing.empty?

        names = missing.map { |i| ":#{i.name}" }.join(", ")
        raise Busybee::MissingInput, "Missing required inputs for #{configuration.job_type} worker: #{names}"
      end

      def input_present?(instance, input)
        Array(input.source).any? { |src| !instance.public_send(:"#{src}s")[input.name.to_s].nil? }
      end

      # Auto-complete's output check, run inside perform's rescue, so a contract
      # violation fails the job as perform's own error would.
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
        escalate_resolution_error(e)
        Logging.warn("Failed to complete #{job.type} job ##{job.key}, will time out and retry", job, error: e)
      end

      def auto_completes?(job, config) = config.complete_job_on_success && job.ready?
      def completion_vars(result) = result.is_a?(Hash) ? result : {}

      # A failed resolution call's escalation (complete_automatically,
      # attempt_auto_fail): a Shutdown re-raises, a shutdown_on match raises one,
      # anything else returns. Call it from a rescue, so a wrap takes the error as
      # its cause.
      def escalate_resolution_error(error)
        raise error if error.is_a?(Shutdown)
        raise Shutdown.new(worker_class: self) if Shutdown.triggered_by?(error, self)
      end

      def handle_failure(job, error, config)
        unless job.ready?
          log_post_resolution_error(job, error)
          return
        end

        attempt_auto_fail(job, error, config)
      end

      def log_post_resolution_error(job, error)
        location = error.backtrace&.first
        suffix = location ? ", at #{location}" : ""
        Logging.warn("Ignoring error from #{job.type} job ##{job.key}, already #{job.status}#{suffix}",
                     job, error: error)
      end

      def attempt_auto_fail(job, error, config)
        job.fail!(Shutdown.unwrap(error), backoff: config.fail_job_backoff)
      rescue StandardError => e
        escalate_resolution_error(e)
        Logging.warn("Failed to fail #{job.type} job ##{job.key}, will time out and retry", job, error: e)
      end
    end
  end
end
