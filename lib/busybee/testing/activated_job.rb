# frozen_string_literal: true

require "rspec/matchers"

require "busybee/durations"
require "busybee/grpc"
require "busybee/serialization"

module Busybee
  module Testing
    # Wrapper around a raw GRPC ActivatedJob providing a fluent API for testing.
    #
    # @example Fluent style
    #   activate_job("my_task")
    #     .expect_variables(order_id: "123")
    #     .and_complete(result: "success")
    #
    # @example Standalone style
    #   job = activate_job("my_task")
    #   expect(job).to have_received_variables(order_id: "123")
    #   job.mark_completed(result: "success")
    #
    class ActivatedJob
      include RSpec::Matchers

      attr_reader :raw, :client

      def initialize(raw_job, client:)
        @raw = raw_job
        @client = client
      end

      def key
        raw.key
      end

      def type
        raw.type
      end

      def process_instance_key
        raw.processInstanceKey
      end

      def bpmn_process_id
        raw.bpmnProcessId
      end

      def retries
        raw.retries
      end

      def priority = raw.priority

      # nil when the job arrived without one (Camunda 8.10+ sends it)
      def process_instance_business_id = raw.businessId.then { |id| id unless id.empty? }

      def deadline
        raw.deadline
      end

      def variables
        @variables ||= Busybee::Serialization.from_json(raw.variables)
      end

      def headers
        @headers ||= Busybee::Serialization.from_json(raw.customHeaders)
      end

      # Assert that job variables include the expected values.
      # Raises RSpec expectation failure if not matched.
      #
      # @param expected [Hash] expected variable key-value pairs
      # @return [self] for chaining
      def expect_variables(expected)
        expect(variables).to include(stringify_keys(expected))
        self
      end

      # Assert that job headers include the expected values.
      # Raises RSpec expectation failure if not matched.
      #
      # @param expected [Hash] expected header key-value pairs
      # @return [self] for chaining
      def expect_headers(expected)
        expect(headers).to include(stringify_keys(expected))
        self
      end

      # Complete the job with optional output variables.
      #
      # @param variables [Hash] variables to merge into process state
      # @return [self]
      def mark_completed(variables = {})
        request = Busybee::GRPC::CompleteJobRequest.new(
          jobKey: key,
          variables: Busybee::Serialization.to_json(variables)
        )
        client.complete_job(request)
        self
      end

      alias and_complete mark_completed

      # Fail the job, which the engine offers again while retries remain.
      #
      # @param message [String, nil] error message
      # @param retries [Integer, nil] retries remaining; by default one fewer than
      #   the job has, as Busybee::Job#fail! sends. 0 raises an incident.
      # @return [self]
      def mark_failed(message = nil, retries: nil)
        request = Busybee::GRPC::FailJobRequest.new(
          jobKey: key,
          retries: retries || [self.retries - 1, 0].max,
          errorMessage: message || ""
        )
        client.fail_job(request)
        self
      end

      alias and_fail mark_failed

      # Throw a BPMN error event.
      #
      # @param code [String] BPMN error code
      # @param message [String, nil] error message
      # @return [self]
      def throw_error_event(code, message = nil)
        request = Busybee::GRPC::ThrowErrorRequest.new(
          jobKey: key,
          errorCode: code,
          errorMessage: message || ""
        )
        client.throw_error(request)
        self
      end

      alias and_throw_error_event throw_error_event

      # Update the job's retry count.
      #
      # @param count [Integer] new retry count
      # @return [self]
      def update_retries(count)
        request = Busybee::GRPC::UpdateJobRetriesRequest.new(
          jobKey: key,
          retries: count
        )
        client.update_job_retries(request)
        self
      end

      # Update the job's timeout, checked as Busybee::Client#update_job_timeout checks it.
      #
      # @param timeout [Integer, ActiveSupport::Duration, String] new timeout
      # @return [self]
      # @raise [ArgumentError] before anything is sent, unless timeout is a positive
      #   number, Duration or numeric String
      def update_timeout(timeout)
        request = Busybee::GRPC::UpdateJobTimeoutRequest.new(
          jobKey: key,
          timeout: Busybee::Durations.milliseconds_from(Busybee::Durations.validate!(:job_timeout, timeout))
        )
        client.update_job_timeout(request)
        self
      end

      # Update the job's priority (Camunda 8.10+).
      #
      # @param priority [Integer] new priority; higher is activated first
      # @return [self]
      def update_priority(priority)
        request = Busybee::GRPC::UpdateJobPriorityRequest.new(
          jobKey: key,
          priority: priority.to_i
        )
        client.update_job_priority(request)
        self
      end

      private

      def stringify_keys(hash)
        hash.transform_keys(&:to_s)
      end
    end
  end
end
