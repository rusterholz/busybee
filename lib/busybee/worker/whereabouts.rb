# frozen_string_literal: true

require "busybee/grpc/error"

module Busybee
  class Worker
    # Where a job goes after a resolution call for it failed, as the warning that
    # follows the failure names it: gone (NOT_FOUND), whatever the engine's refusal
    # says (FAILED_PRECONDITION), or back once its job_timeout lapses, to a worker
    # that polls. A job no runner took in carries no mode.
    module Whereabouts
      NOT_FOUND = "which the engine no longer has"
      BUSINESS_ID = "which can't be completed with that business ID"
      # FAILED_PRECONDITION's endings by the engine's details, first match wins;
      # a reworded engine message is one more row.
      REFUSALS = [
        [/but it is in state '/, "which another activation already resolved"],
        [/already has a business id assigned/, BUSINESS_ID],
        [/a business id can only be assigned to root process instances/, BUSINESS_ID]
      ].freeze
      BY_MODE = {
        polling: "left to time out and be polled again",
        hybrid: "left to time out and be polled again",
        streaming: "left to time out, must be polled for"
      }.freeze

      def self.of(job, error)
        from_engine(error) || BY_MODE.fetch(job.worker_status&.worker_mode, "left to time out")
      end

      def self.from_engine(error)
        return unless error.is_a?(Busybee::GRPC::Error)
        return NOT_FOUND if error.grpc_status == :not_found
        return unless error.grpc_status == :failed_precondition

        REFUSALS.find { |pattern, _| pattern.match?(error.grpc_details.to_s) }&.last
      end
      private_class_method :from_engine
    end
  end
end
