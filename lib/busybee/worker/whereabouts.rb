# frozen_string_literal: true

require "busybee/grpc/error"

module Busybee
  class Worker
    # Where a job goes after a resolution call for it failed, as the warning that
    # follows the failure names it: gone (NOT_FOUND), or back once its job_timeout
    # lapses, to a worker that polls. A job no runner took in carries no mode.
    module Whereabouts
      GONE = "which the engine no longer has"
      BY_MODE = {
        polling: "left to time out and be polled again",
        hybrid: "left to time out and be polled again",
        streaming: "left to time out, must be polled for"
      }.freeze

      def self.of(job, error)
        return GONE if error.is_a?(Busybee::GRPC::Error) && error.grpc_status == :not_found

        BY_MODE.fetch(job.worker_status&.worker_mode, "left to time out")
      end
    end
  end
end
