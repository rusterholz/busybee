# frozen_string_literal: true

require "active_support/core_ext/module/delegation"

require "busybee/client/call"
require "busybee/durations"
require "busybee/error"
require "busybee/job/activation"
require "busybee/job/business_id"
require "busybee/job/context"
require "busybee/job/error_formatting"
require "busybee/job/payload"
require "busybee/job/resolution"
require "busybee/job/timestamps"
require "busybee/logging"
require "busybee/serialization"

module Busybee
  # Represents a job activated from Zeebe for processing by a worker.
  #
  # Wraps the raw GRPC ActivatedJob protobuf with a Ruby-idiomatic interface.
  # Tracks job status to prevent double-completion bugs.
  #
  # @example Complete a job
  #   job = Busybee::Job.new(raw_job, client: client)
  #   job.complete!(result: "success")
  #
  # @example Fail a job with retry
  #   job.fail!("Payment gateway timeout", retries: 3, backoff: 30.seconds)
  #
  # @example Throw a BPMN error
  #   job.throw_bpmn_error!(:order_not_found, "Order #{order_id} not found")
  #
  class Job
    include ErrorFormatting

    attr_reader :client, :payload, :timestamps, :context

    delegate :key, :type, :job_type, :process_instance_key, :bpmn_process_id, :element_id,
             :variables, :headers,
             to: :payload
    delegate :source, :buffered?, :worker, :worker_class, :worker_status, to: :activation
    delegate :status, :result, :error, :error_class, :error_message, :error_code,
             :ready?, :complete?, :completed?, :failed?, :error?, :errored?, :resolved?,
             to: :resolution
    delegate :perform_duration_ms, :resolution_duration_ms, :execution_duration_ms,
             :buffer_latency_ms, :total_duration_ms, :post_resolution_ms, :setup_duration_ms,
             to: :timestamps

    # Per-moment timestamp readers (job.activated_at etc.), kind arg and its :utc
    # default included; job.timestamps.stamp! stays the only write surface.
    delegate(*Timestamps.timestamp_names, to: :timestamps)

    # Container identity (Busybee.worker_name); the per-job worker instance is
    # job.worker; this is the process/container the job ran in.
    delegate :worker_name, to: :Busybee

    # The `buffered` filter key's reader, since a kwarg can't carry buffered?'s `?`.
    def buffered = buffered? # rubocop:disable Naming/PredicateMethod

    # Create a new Job wrapper.
    #
    # @param raw_job [Busybee::GRPC::ActivatedJob] The raw GRPC job protobuf
    # @param client [Busybee::Client] The client instance for completing/failing jobs
    def initialize(raw_job, client:)
      @payload = Payload.new(raw_job)
      @client = client
      @activation = Activation.new
      @resolution = Resolution.new
      @context = Context.new
      @timestamps = Timestamps.new
      @business_id = BusinessId.new(self)
    end

    # Route kwargs through the Job's typed POROs: Activation::KEYS land in
    # Activation; Resolution::OWNED_KEYS are dropped with a warning, being
    # #complete!/#fail!/#throw_bpmn_error!'s to set; Context absorbs the rest.
    def set_context(**kwargs)
      warn_about_reserved_keys(kwargs)
      kwargs = kwargs.except(*Resolution::OWNED_KEYS)
      activation.harvest!(kwargs)
      context.absorb(kwargs)
      self
    end

    # Low-cardinality projection of the job's state (suitable for metric
    # labels): each PORO's contribution, later winning on key collision
    # (payload < activation < resolution < timestamps < context).
    def context_tags
      payload.context_tags.
        merge(activation.context_tags).
        merge(resolution.context_tags).
        merge(@timestamps.context_tags).
        merge(@context.context_tags)
    end

    # High-cardinality projection of the job's state. Strict superset of
    # context_tags: each component's logging_context contains everything its
    # context_tags does plus additional unbounded-dimension values. Job prepends
    # the values it owns (see owned_logging_context).
    def logging_context
      owned_logging_context.
        merge(payload.logging_context).
        merge(activation.logging_context).
        merge(resolution.logging_context).
        merge(@timestamps.logging_context).
        merge(@context.logging_context)
    end

    # Number of retries remaining. Layers an override from update_retries on
    # top of the protobuf value.
    # @return [Integer]
    def retries = @retries_override || payload.retries

    # Job deadline as a frozen Time. Layers an override from update_timeout on
    # top of the protobuf value.
    # @return [Time]
    def deadline = @deadline_override || payload.deadline

    # Job priority; higher is activated first. Layers an override from
    # update_priority on top of the protobuf value. Camunda 8.10+; reads 0 from an older gateway.
    # @return [Integer]
    def priority = @priority_override || payload.priority

    # Staged business ID, else the one the job arrived with (Camunda 8.10+).
    # @return [String, nil]
    def process_instance_business_id = @business_id.current

    # Stage a business ID to assign to the process instance with this job's
    # completion, manual or automatic (Camunda 8.10+); nil clears it.
    # @raise [Busybee::BusinessIdAlreadyAssigned] if the job arrived with one
    # @raise [ArgumentError] if value is empty or past 256 characters (emoji count as two)
    # @raise [Busybee::JobAlreadyHandled] if the job is already resolved
    def process_instance_business_id=(value)
      ensure_resolvable!("assign a business ID through")
      @business_id.stage(value)
    end

    # Complete the job with optional output variables.
    #
    # @param vars [Hash] Variables to return to the workflow engine
    # @return [Object] Response from complete_job operation
    # @raise [Busybee::JobAlreadyHandled] if job has already been completed, failed, or errored
    def complete!(vars = {})
      ensure_resolvable!("complete")
      validate_outputs!(vars)

      warn_discarded_result(vars) if resolution.result_set?
      resolution.set_result(vars)
      correlated { @client.complete_job(key, vars: resolution.result || {}, **@business_id.completion_kwargs) }.tap do
        resolve!(:complete)
        log_resolution("Completed")
      end
    end

    # Fail the job with an error message.
    #
    # @param message_or_exception [String, Exception] Error message or exception
    # @param retries [Integer, nil] Override retry count
    # @param backoff [Integer, ActiveSupport::Duration, nil] Backoff before retry; omitted, the
    #   job's fail_job_backoff context (set by the runner that took it in), else
    #   Busybee.default_fail_job_backoff
    # @return [Object] Response from fail_job operation
    # @raise [Busybee::JobAlreadyHandled] if job has already been completed, failed, or errored
    def fail!(message_or_exception, retries: nil, backoff: nil)
      ensure_resolvable!("fail")

      message = format_error_message(message_or_exception)
      given_exception = message_or_exception.is_a?(Exception)
      resolution.set_error(given_exception ? { error: message_or_exception } : { error_message: message })

      new_retries = next_retries(retries)
      backoff = activation.fail_job_backoff if backoff.nil?
      correlated { @client.fail_job(key, message, retries: new_retries, backoff: backoff) }.tap do
        @retries_override = new_retries
        resolve!(:failed)
        log_failure(message_or_exception, new_retries)
      end
    end

    # Throw a BPMN error to be caught by an error boundary event.
    #
    # @param code_or_exception [String, Symbol, Exception] Error code or exception
    # @param message [String] Optional error message
    # @return [Object] Response from throw_bpmn_error operation
    # @raise [Busybee::JobAlreadyHandled] if job has already been completed, failed, or errored
    def throw_bpmn_error!(code_or_exception, message = "")
      ensure_resolvable!("throw BPMN error on")

      code = format_error_code(code_or_exception)
      message = code_or_exception.message if code_or_exception.is_a?(Exception) && message.empty?
      resolution.set_error(bpmn_error_data(code_or_exception, code, message))

      correlated { @client.throw_bpmn_error(key, code, message: message) }.tap do
        resolve!(:error)
        log_resolution("Threw BPMN error #{code} on", (message unless message.empty?))
      end
    end

    # Update the retry count for this job.
    #
    # @param count [Integer] The new number of retries
    # @return [Object] Response from update_job_retries operation
    # @raise [Busybee::GRPC::Error] if the update fails
    def update_retries(count)
      correlated { @client.update_job_retries(key, count) }.tap { @retries_override = count }
    end

    # Update the timeout for this job.
    #
    # @param duration [Integer, ActiveSupport::Duration, String] New timeout in milliseconds
    # @return [Object] Response from update_job_timeout operation
    # @raise [ArgumentError] unless duration is a positive number, Duration or numeric String
    # @raise [Busybee::GRPC::Error] if the update fails
    def update_timeout(duration)
      correlated { @client.update_job_timeout(key, duration) }.tap do
        sent_ms = Busybee::Durations.milliseconds_from(duration) # what the client sent, once it checked duration
        @deadline_override = (Time.now.utc + Busybee::Durations.seconds_from(sent_ms)).freeze
      end
    end

    # Update the priority of this job (Camunda 8.10+).
    #
    # @param priority [Integer] The new priority; higher is activated first
    # @return [Object] Response from update_job_priority operation
    # @raise [Busybee::GRPC::Error] if the update fails
    def update_priority(priority)
      correlated { @client.update_job_priority(key, priority) }.tap { @priority_override = priority.to_i }
    end

    # ===== Framework-write seam (underscore idiom; no public setters) =====

    # Record perform's return as the result. Set-once, first Hash wins; anything
    # else is a no-op. Independent of the error axis, and never resolves the job.
    def _record_result(value) = resolution.set_result(value)

    # Record why the work failed. Set-once on its own axis (see _record_result).
    def _record_error(error) = resolution.set_error(error)

    private

    attr_reader :activation, :resolution

    # logging_context's share that only the Job can give: its own overrides, and the
    # container's worker_name, logging-only as on a worker's lines.
    def owned_logging_context
      { retries: retries, deadline: deadline, priority: priority,
        process_instance_business_id: process_instance_business_id, worker_name: worker_name }.compact
    end

    # The attached worker's output contract, on the vars passed and on a recorded result (what's sent).
    def validate_outputs!(vars)
      return unless worker

      [vars, resolution.result].compact.uniq(&:object_id).each do |outgoing|
        worker.class.validate_required_outputs!(outgoing)
        worker.class.validate_undeclared_outputs!(outgoing)
      end
    end

    # The job's own engine calls carry it on any thread, an async worker's included.
    def correlated(&) = Client::Call.with_job(self, &)

    # "<verb> <type> job #<key>", then the detail, if any, after a colon.
    def log_resolution(verb, detail = nil, tail: "")
      Logging.info("#{verb} #{type} job ##{key}#{tail}#{": #{detail}" if detail}", self)
    end

    # error: takes only an Exception, so a plain message rides in the text.
    def log_failure(message_or_exception, retries)
      tail = ", #{retries} #{retries == 1 ? 'retry' : 'retries'} left"
      return log_resolution("Failed", message_or_exception, tail: tail) unless message_or_exception.is_a?(Exception)

      Logging.info("Failed #{type} job ##{key}#{tail}", self, error: message_or_exception)
    end

    # The result axis is set-once, so a complete! after perform's return value
    # was captured sends that value and drops these vars: say so, not silently.
    # The equality escape is for auto-complete, handing back the very object it
    # captured; HWIA#== doesn't convert the other side's symbol keys, so this
    # compares identity in practice.
    def warn_discarded_result(vars)
      return unless vars.is_a?(Hash) && vars.any?
      return if resolution.result == vars

      Logging.warn("Discarding variables passed to complete! on #{type} job ##{key}, " \
                   "result already captured from perform's return value", self)
    end

    # The resolution ops' shared fire-once guard.
    def ensure_resolvable!(verb)
      return if ready?

      raise Busybee::JobAlreadyHandled, "Cannot #{verb} job #{key} because it is already #{status}"
    end

    # Failing spends one retry: Zeebe doesn't auto-decrement on FailJob, the
    # worker owns it. A bare fail! decrements the current count; an explicit
    # retries: (incl. 0) sets it outright. Either way #retries mirrors it after.
    def next_retries(explicit)
      explicit || [(@retries_override || payload.retries) - 1, 0].max # a job arriving with 0 sends 0, not -1
    end

    # Stamp resolved_at and advance Resolution to its terminal status (fire-once);
    # the calling lifecycle method captured the outcome data before its call.
    def resolve!(status)
      @timestamps.stamp!(:resolved_at)
      resolution.resolve_to(status)
    end

    def warn_about_reserved_keys(kwargs)
      reserved = kwargs.keys & Resolution::OWNED_KEYS
      reserved.each do |reserved_key|
        Logging.warn("Dropping :#{reserved_key} passed to Job#set_context on #{type} job ##{key}; " \
                     "use complete!, fail! or throw_bpmn_error! for outcome data", self)
      end
    end
  end
end
