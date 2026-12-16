# frozen_string_literal: true

require "active_support/core_ext/hash/indifferent_access"

module Busybee
  class Job
    # A Job's resolution: its status (`:ready`, then once `:complete`, `:failed`
    # or `:error`, through `resolve_to`) and the outcome captured with it, on two
    # set-once axes, `set_result` and `set_error`. The axes are independent, so
    # both can land: a `fail!` inside `perform` that then returns a Hash records
    # the error and the Hash.
    #
    # `status` is the engine's ledger, advancing only after a resolution call
    # succeeds; `result` and `error` record what the worker saw. The two can
    # diverge: `:failed` beside an engine incident, `:ready` beside a job the
    # engine still holds as activated. Held privately by Job, which delegates.
    class Resolution
      # Error-shaped fields recognized by `set_error` when given a Hash.
      DATA_KEYS = %i[error error_message error_code].freeze

      # Reserved at `Job#set_context`, whose warning steers callers to
      # `complete!`, `fail!` and `throw_bpmn_error!`.
      OWNED_KEYS = (%i[status result] + DATA_KEYS).freeze

      attr_reader :status, :result, *DATA_KEYS

      def initialize
        @status = :ready
        @result_set = false
        @error_set = false
      end

      def resolve_to(status)
        raise "Resolution already set to #{@status.inspect}" unless ready?

        @status = status
      end

      # The success result: the first Hash wins, frozen with indifferent access;
      # anything else is a no-op.
      def set_result(value) # rubocop:disable Naming/AccessorMethodName
        return if @result_set
        return unless value.is_a?(Hash)

        @result = value.with_indifferent_access.freeze
        @result_set = true
      end

      # The failure outcome: the first recognized payload wins. An Exception, or a
      # Hash of `:error`, `:error_message`, `:error_code` (nils dropped); anything
      # else is a no-op.
      def set_error(error_or_data) # rubocop:disable Naming/AccessorMethodName
        return if @error_set

        data = error_data_from(error_or_data)
        return if data.empty?

        apply_error_data(data)
        @error_set = true
      end

      # Whether a Hash was recorded; read this, not `result.nil?`, which a future
      # "no output" sentinel could make ambiguous.
      def result_set?
        @result_set
      end

      # Whether set_error captured anything.
      def error_set?
        @error_set
      end

      def ready?
        status == :ready
      end

      def complete?
        status == :complete
      end
      alias completed? complete?

      def failed?
        status == :failed
      end

      def error?
        status == :error
      end
      alias errored? error?

      def resolved?
        !ready?
      end

      # The explicit error_message, else the carried exception's; nil without either.
      def error_message
        @error_message || @error&.message
      end

      # The carried exception's class, or nil (a failure given only a message or code).
      def error_class = @error&.class

      # The error by class name, a label like status.
      def context_tags
        { status: @status, error_class: error_class&.name }.compact
      end

      # Never the result: it is workflow-instance data, perhaps personal. The error
      # by class and message, as Client::Call names one.
      def logging_context
        context_tags.merge(
          error_message: error_message,
          error_code: @error_code
        ).compact
      end

      private

      def error_data_from(error_or_data)
        case error_or_data
        when Exception then { error: error_or_data }
        when Hash then error_or_data.slice(*DATA_KEYS).compact
        else {}
        end
      end

      def apply_error_data(data)
        @error         = data[:error]         if data.key?(:error)
        @error_message = data[:error_message] if data.key?(:error_message)
        @error_code    = data[:error_code]    if data.key?(:error_code)
      end
    end
  end
end
