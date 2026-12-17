# frozen_string_literal: true

require "busybee/durations"
require "busybee/grpc"
require "busybee/job"
require "busybee/job_stream"
require "busybee/serialization"

module Busybee
  class Client
    # Job completion, failure, and error throwing operations.
    module JobOperations
      # Complete a job with optional output variables.
      #
      # @param job_key [Integer] The unique job identifier
      # @param vars [Hash] Variables to return to the workflow engine
      # @param business_id [String, nil] Business ID to assign to the job's own process
      #   instance, which must be a root, as part of the completion (Camunda 8.10+; an
      #   older gateway ignores it)
      # @return [Object] Response from the gateway (truthy)
      # @raise [Busybee::GRPC::Error] if completion fails, with grpc_status
      #   :failed_precondition when the instance can't take the business ID,
      #   as for a call activity's child job
      #
      # @example Complete a job without variables
      #   client.complete_job(123456)
      #
      # @example Complete a job with variables
      #   client.complete_job(123456, vars: { result: "success", orderId: 999 })
      #
      # @example Complete a job and assign its process instance a business ID
      #   client.complete_job(123456, business_id: "ORD-123")
      #
      def complete_job(job_key, vars: {}, business_id: nil)
        request = Busybee::GRPC::CompleteJobRequest.new(
          jobKey: job_key.to_i,
          variables: Busybee::Serialization.to_json(vars)
        )
        request.businessId = business_id.to_s unless business_id.nil?

        run_hooked(:complete_job, request)
      end

      # Fail a job with an error message.
      #
      # @param job_key [Integer] The unique job identifier
      # @param error_message [String] Error message describing the failure
      # @param retries [Integer, nil] The job's remaining retries after this failure; omitted, 0,
      #   so the engine raises an incident (the client can't decrement a count it never holds)
      # @param backoff [Integer, ActiveSupport::Duration, nil] Delay before retry in milliseconds
      # @return [Object] Response from the gateway (truthy)
      # @raise [Busybee::GRPC::Error] if failure operation fails
      #
      # @example Spend one retry, with the default backoff
      #   client.fail_job(job.key, "Payment gateway timeout", retries: job.retries - 1)
      #
      # @example Fail with custom backoff duration
      #   client.fail_job(job.key, "Rate limited", retries: 2, backoff: 30.seconds)
      #
      # @example Fail for good, raising an incident
      #   client.fail_job(job.key, "Order is corrupt", retries: 0)
      #
      def fail_job(job_key, error_message, retries: nil, backoff: nil)
        backoff_ms = Busybee::Durations.milliseconds_from(backoff || Busybee.default_fail_job_backoff)

        request = Busybee::GRPC::FailJobRequest.new(
          jobKey: job_key.to_i,
          errorMessage: error_message.to_s,
          retryBackOff: backoff_ms
        )

        request.retries = retries.to_i if retries

        run_hooked(:fail_job, request)
      end

      # Throw a BPMN error to be caught by an error boundary event.
      #
      # @param job_key [Integer] The unique job identifier
      # @param error_code [String] BPMN error code (typically UPPERCASE_SNAKE_CASE)
      # @param message [String] Optional error message for context
      # @return [Object] Response from the gateway (truthy)
      # @raise [Busybee::GRPC::Error] if throw operation fails
      #
      # @example Throw a BPMN error
      #   client.throw_bpmn_error(123456, "ORDER_NOT_FOUND", message: "Order 550e8400 not found")
      #
      # @example Throw a BPMN error without message
      #   client.throw_bpmn_error(123456, "PAYMENT_FAILED")
      #
      def throw_bpmn_error(job_key, error_code, message: "")
        request = Busybee::GRPC::ThrowErrorRequest.new(
          jobKey: job_key.to_i,
          errorCode: error_code.to_s,
          errorMessage: message.to_s
        )

        run_hooked(:throw_error, request)
      end

      # Update the retry count for a job.
      #
      # @param job_key [Integer] The unique job identifier
      # @param retries [Integer] The new number of retries
      # @return [Object] Response from the gateway (truthy)
      # @raise [Busybee::GRPC::Error] if update operation fails
      #
      # @example Update job retries
      #   client.update_job_retries(123456, 5)
      #
      def update_job_retries(job_key, retries)
        request = Busybee::GRPC::UpdateJobRetriesRequest.new(
          jobKey: job_key.to_i,
          retries: retries.to_i
        )

        run_hooked(:update_job_retries, request)
      end

      # Update the timeout for a job.
      #
      # @param job_key [Integer] The unique job identifier
      # @param timeout [Integer, ActiveSupport::Duration, String] New timeout in milliseconds, checked
      #   as the job_timeout setting is
      # @return [Object] Response from the gateway (truthy)
      # @raise [ArgumentError] unless timeout is a positive number, Duration or numeric String
      # @raise [Busybee::GRPC::Error] if update operation fails
      #
      # @example Update job timeout with milliseconds
      #   client.update_job_timeout(123456, 30_000)
      #
      # @example Update job timeout with Duration
      #   client.update_job_timeout(123456, 30.seconds)
      #
      def update_job_timeout(job_key, timeout)
        timeout_ms = Busybee::Durations.milliseconds_from(Busybee::Durations.validate!(:job_timeout, timeout))

        request = Busybee::GRPC::UpdateJobTimeoutRequest.new(
          jobKey: job_key.to_i,
          timeout: timeout_ms
        )

        run_hooked(:update_job_timeout, request)
      end

      # Update the priority of a job (Camunda 8.10+). Zeebe activates
      # higher-priority jobs first; priority is any integer, default 0.
      #
      # @param job_key [Integer] The unique job identifier
      # @param priority [Integer] The new priority
      # @return [Object] Response from the gateway (truthy)
      # @raise [Busybee::GRPC::Error] if update operation fails, with grpc_status
      #   :unimplemented on a gateway older than 8.10
      #
      # @example Move a job ahead of its peers
      #   client.update_job_priority(123456, 100)
      #
      def update_job_priority(job_key, priority)
        request = Busybee::GRPC::UpdateJobPriorityRequest.new(
          jobKey: job_key.to_i,
          priority: priority.to_i
        )

        run_hooked(:update_job_priority, request)
      end

      # Activate and process jobs with a block (bounded, non-streaming).
      #
      # @param job_type [String] The job type to activate
      # @param max_jobs [Integer, nil] Maximum number of jobs to activate
      #   (defaults to Busybee.default_max_jobs)
      # @param job_timeout [Integer, ActiveSupport::Duration, nil] Job lock timeout in milliseconds
      #   (defaults to Busybee.default_job_timeout)
      # @param request_timeout [Integer, ActiveSupport::Duration, nil] Request timeout in milliseconds
      #   (defaults to Busybee.default_polling_request_timeout)
      # @yield [job] Yields each activated job to the block
      # @yieldparam job [Busybee::Job] The activated job
      # @return [Integer] Count of jobs processed
      # @raise [ArgumentError] if no block given
      # @raise [Busybee::GRPC::Error] if activation fails
      #
      # @example Process jobs
      #   client.with_each_job("send-email") do |job|
      #     send_email(job.variables.email, job.variables.subject)
      #     job.complete!
      #   end
      #
      def with_each_job(job_type, max_jobs: nil, job_timeout: nil, request_timeout: nil)
        raise ArgumentError, "block required" unless block_given?

        count = 0
        responses = run_hooked(:activate_jobs, activate_jobs_request(job_type, max_jobs, job_timeout, request_timeout))

        # Lazy enumerator: a status error (backpressure too) raises on read,
        # outside run_hooked, so the rescue below wraps it.
        responses.each do |response|
          received = Process.clock_gettime(Process::CLOCK_MONOTONIC) # the batch's later jobs wait from here
          response.jobs.each do |raw_job|
            job = Busybee::Job.new(raw_job, client: self)
            job.timestamps._received_at!(received)
            yield job
            count += 1
          end
        end

        count
      rescue ::GRPC::BadStatus => e
        raise Busybee::GRPC::Error.wrap(e, "Job activation failed")
      end

      # Open a long-lived stream for job activation.
      #
      # Unlike {#with_each_job}, this method returns a {Busybee::JobStream} that
      # continuously receives jobs as they become available. The stream remains
      # open until explicitly closed via {Busybee::JobStream#close}.
      #
      # @note The stream blocks while iterating. Call {Busybee::JobStream#close}
      #   from another thread or use a signal handler to terminate the stream.
      #
      # @param job_type [String] The job type to activate
      # @param job_timeout [Integer, ActiveSupport::Duration, nil] Job lock timeout in milliseconds
      #   (defaults to Busybee.default_job_timeout)
      # @return [Busybee::JobStream] Stream of activated jobs
      # @raise [Busybee::GRPC::Error] if stream creation fails
      #
      # @example Process jobs with graceful shutdown
      #   stream = client.open_job_stream("send-email", job_timeout: 60.seconds)
      #   trap("INT") { stream.close }
      #
      #   stream.each do |job|
      #     send_email(job.variables)
      #     job.complete!
      #   end
      #
      def open_job_stream(job_type, job_timeout: nil)
        job_timeout ||= Busybee.default_job_timeout

        request = Busybee::GRPC::StreamActivatedJobsRequest.new(
          type: job_type.to_s,
          worker: Busybee.worker_name,
          timeout: Busybee::Durations.milliseconds_from(job_timeout)
        )

        Busybee::JobStream.new(run_hooked(:stream_activated_jobs, request, return_op: true), client: self)
      end

      private

      def activate_jobs_request(job_type, max_jobs, job_timeout, request_timeout)
        poll_for = request_timeout || Busybee.default_polling_request_timeout

        Busybee::GRPC::ActivateJobsRequest.new(
          type: job_type.to_s,
          worker: Busybee.worker_name,
          maxJobsToActivate: (max_jobs || Busybee.default_max_jobs).to_i,
          timeout: Busybee::Durations.milliseconds_from(job_timeout || Busybee.default_job_timeout),
          requestTimeout: Busybee::Durations.milliseconds_from(poll_for)
        )
      end
    end
  end
end
