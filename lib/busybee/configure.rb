# frozen_string_literal: true

require "busybee/credentials"
require "busybee/durations"
require "busybee/logging"
require "busybee/worker/shutdown"

module Busybee
  # Validated setters for gem-level configuration.
  # Included into Busybee's singleton class; readers live in busybee.rb.
  module Configure # rubocop:disable Metrics/ModuleLength
    # The vocabularies these setters (and RuntimeConfig, and the worker DSL) accept.
    VALID_CREDENTIAL_TYPES = %i[insecure tls oauth camunda_cloud].freeze # one per credential class
    VALID_LOG_FORMATS = %i[text json].freeze
    VALID_WORKER_MODES = %i[polling streaming hybrid].freeze

    class << self
      # Why shutdown_on and shutdown_on_errors refuse a class busybee handles on its
      # own, or nil for one they take. Ancestors (StandardError, Busybee::Error) still match one.
      def shutdown_on_refusal(klass, setting)
        return unless klass.is_a?(Class)

        _, why = Busybee::Worker::Shutdown::HANDLED_BY_BUSYBEE.find { |handled, _| klass <= handled }
        "#{setting} doesn't accept #{klass}: #{why}" if why
      end

      # How config.x.busybee and YAML read a toggle: false and "false" are false (so is
      # "false" from ENV), anything else is true; nil or a blank String, nil (unset).
      def boolean_from(value)
        return if value.nil? || (value.is_a?(String) && value.strip.empty?)

        value.to_s != "false"
      end

      # default_max_jobs='s reader, shared with max_jobs in YAML and the worker DSL:
      # the value to assign, or ArgumentError.
      def validate_positive_integer!(name, value)
        value = value.to_i if value.is_a?(String) && value.match?(/\A\d+\z/)
        unless value.is_a?(Integer)
          raise ArgumentError,
                "#{name} accepts a positive Integer or numeric String, got #{value.inspect} (#{value.class})"
        end
        raise ArgumentError, "#{name} must be positive, got #{value}" unless value.positive?

        value
      end

      # default_buffer_throttle='s reader, shared with YAML's buffer_throttle. Three-state
      # on top of the gem-wide duration contract: false means "no throttle", true means
      # "yield without waiting", and anything else is a duration read like every other one.
      def validate_buffer_throttle!(name, value)
        return 0 if value == true
        return false if value == false

        throttle = Busybee::Durations.validate!(name, value)
        raise ArgumentError, "#{name} must be non-negative, got #{value.inspect}" if throttle.negative?

        throttle
      end
    end

    # --- String configs ---

    def cluster_address=(value)
      if value.nil?
        @cluster_address = nil
        return
      end

      validate_string!(:cluster_address, value)
      @cluster_address = value.to_s
    end

    def worker_name=(value)
      if value.nil?
        @worker_name = nil
        return
      end

      validate_string!(:worker_name, value)
      @worker_name = value.to_s
    end

    # --- Boolean configs ---

    def default_input_required=(value)
      if value.nil?
        @default_input_required = nil
        return
      end

      validate_boolean!(:default_input_required, value)
      @default_input_required = value
    end

    def default_max_jobs=(value)
      @default_max_jobs = value.nil? ? nil : validate_positive_integer!(:default_max_jobs, value)
    end

    def default_output_required=(value)
      if value.nil?
        @default_output_required = nil
        return
      end

      validate_boolean!(:default_output_required, value)
      @default_output_required = value
    end

    def default_strict_outputs=(value)
      if value.nil?
        @default_strict_outputs = nil
        return
      end

      validate_boolean!(:default_strict_outputs, value)
      @default_strict_outputs = value
    end

    def default_buffer=(value)
      if value.nil?
        @default_buffer = nil
        return
      end

      validate_boolean!(:default_buffer, value)
      @default_buffer = value
    end

    def grpc_retry_enabled=(value)
      if value.nil?
        @grpc_retry_enabled = nil
        return
      end

      validate_boolean!(:grpc_retry_enabled, value)
      @grpc_retry_enabled = value
    end

    # --- Duration configs (Integer ms or ActiveSupport::Duration) ---

    def default_fail_job_backoff=(value)
      @default_fail_job_backoff = value.nil? ? nil : validate_duration!(:default_fail_job_backoff, value)
    end

    def default_job_timeout=(value)
      @default_job_timeout = value.nil? ? nil : validate_duration!(:default_job_timeout, value)
    end

    def default_polling_request_timeout=(value)
      @default_polling_request_timeout = value.nil? ? nil : validate_duration!(:default_polling_request_timeout, value)
    end

    def default_max_poll_backoff=(value)
      @default_max_poll_backoff = value.nil? ? nil : Durations.validate_positive!(:default_max_poll_backoff, value)
    end

    def default_message_ttl=(value)
      @default_message_ttl = value.nil? ? nil : validate_duration!(:default_message_ttl, value)
    end

    def grpc_retry_delay=(value)
      @grpc_retry_delay = value.nil? ? nil : validate_duration!(:grpc_retry_delay, value)
    end

    def default_backpressure_delay=(value)
      @default_backpressure_delay = value.nil? ? nil : validate_duration!(:default_backpressure_delay, value)
    end

    def shutdown_wait_timeout=(value)
      @shutdown_wait_timeout = value.nil? ? nil : validate_duration!(:shutdown_wait_timeout, value)
    end

    # Keepalive durations carry one extra state beyond the usual nil-resets-to-default:
    # an explicit false disables keepalive. false is stored verbatim (not routed through
    # validate_duration!, which rejects it); nil and everything else behave as normal.
    def grpc_keepalive_interval=(value)
      @grpc_keepalive_interval = keepalive_duration(:grpc_keepalive_interval, value)
    end

    def grpc_keepalive_timeout=(value)
      @grpc_keepalive_timeout = keepalive_duration(:grpc_keepalive_timeout, value)
    end

    # --- Buffer throttle (three-state: false/nil = off, true → 0, Numeric = ms) ---

    def default_buffer_throttle=(value)
      @default_buffer_throttle = value.nil? ? nil : validate_buffer_throttle!(:default_buffer_throttle, value)
    end

    # --- Worker mode ---

    def default_worker_mode=(value)
      if value.nil?
        @default_worker_mode = nil
        return
      end

      validate_worker_mode!(:default_worker_mode, value)
      @default_worker_mode = value.to_sym
    end

    # --- Error class list ---

    def grpc_retry_errors=(value)
      if value.nil?
        @grpc_retry_errors = nil
        return
      end

      validate_error_classes!(:grpc_retry_errors, value)
      @grpc_retry_errors = value
    end

    # --- Backpressure statuses (gRPC status symbols, not classes) ---

    def backpressure_statuses=(value)
      if value.nil?
        @backpressure_statuses = nil
        return
      end

      validate_status_symbols!(:backpressure_statuses, value)
      @backpressure_statuses = value
    end

    # --- Shutdown errors (Array coercion, validates each is StandardError subclass) ---

    def shutdown_on_errors=(value)
      coerced = Array(value)
      coerced.each do |klass|
        refusal = Configure.shutdown_on_refusal(klass, "shutdown_on_errors")
        raise ArgumentError, refusal if refusal
        next if klass.is_a?(Class) && klass <= StandardError

        raise ArgumentError,
              "shutdown_on_errors expects StandardError subclasses, got #{klass.inspect} (#{klass.class})"
      end
      @shutdown_on_errors = coerced
    end

    # --- Logger ---

    # Any assignment configures the logger, nil included, and no default replaces it.
    def logger=(value)
      @logger_configured = true
      @logger = value
    end

    # The logger used until one is configured: the busybee command's, then Rails.logger.
    # @api private
    def _default_logger=(value)
      @logger = value unless @logger_configured
    end

    # --- Values from the busybee command ---

    # Applies a value from the busybee command's flags or YAML to a field nothing has set,
    # remembering its source; a value already there stands. The setter runs either way,
    # unless the command already read the value with the setter's own validator
    # (validated: true). Returns [value already there, flag's value as set].
    # @api private
    def _apply_from_cli(field, value, source, validated: false)
      slot = :"@#{field}"
      configured = instance_variable_get(slot)
      validated ? instance_variable_set(slot, value) : public_send(:"#{field}=", value)
      flagged = instance_variable_get(slot)
      configured.nil? ? (@cli_sources ||= {})[field] = [source, flagged] : instance_variable_set(slot, configured)
      [configured, flagged]
    end

    # Whether two values of one setting agree, a duration in whichever unit it came.
    # Plain == would match 30.seconds to 30 (milliseconds here) and not to 30_000.
    # @api private
    def _same_setting?(left, right)
      return left == right unless left.is_a?(Numeric) && right.is_a?(Numeric)

      Durations.seconds_from(left) == Durations.seconds_from(right)
    end

    # [source, value] while field still holds what the busybee command applied, else nil.
    # @api private
    def _cli_source(field)
      source, value = @cli_sources&.[](field)
      [source, value] if source && instance_variable_get(:"@#{field}") == value
    end

    # --- Log format ---

    def log_format=(value)
      if value.nil?
        @log_format = nil
        return
      end

      str_value = value.to_s
      if VALID_LOG_FORMATS.include?(str_value.to_sym)
        @log_format = str_value.to_sym
      else
        Logging.warn("Invalid log_format: #{str_value.inspect}. Valid formats: #{VALID_LOG_FORMATS.join(', ')}")
      end
    end

    # --- Credential type ---

    def credential_type=(value)
      if value.nil?
        @credential_type = nil
        return
      end

      str_value = value.to_s
      if VALID_CREDENTIAL_TYPES.include?(str_value.to_sym)
        @credential_type = str_value.to_sym
      else
        Logging.warn("Invalid credential_type: #{str_value.inspect}. Valid types: #{VALID_CREDENTIAL_TYPES.join(', ')}")
      end
    end

    # --- Credentials object ---

    def credentials=(value)
      if value.nil?
        @credentials = nil
        return
      end

      unless value.is_a?(Busybee::Credentials)
        raise ArgumentError, "credentials must be a Busybee::Credentials object, got #{value.class}"
      end

      @credentials = value
    end

    private

    # nil (reset to default) and false (disable) pass through untouched; anything
    # else is a normal duration.
    def keepalive_duration(name, value)
      return value if value.nil? || value == false

      validate_duration!(name, value)
    end

    # Validates and coerces a duration config value; the contract lives in
    # Durations (the gem-wide duration-input home).
    def validate_duration!(name, value) = Busybee::Durations.validate!(name, value)

    def validate_boolean!(name, value)
      return if [true, false].include?(value)

      raise ArgumentError, "#{name} accepts true or false, got #{value.inspect} (#{value.class})"
    end

    def validate_positive_integer!(name, value) = Configure.validate_positive_integer!(name, value)
    def validate_buffer_throttle!(name, value) = Configure.validate_buffer_throttle!(name, value)

    def validate_string!(name, value)
      return if value.is_a?(String) || value.is_a?(Symbol)

      raise ArgumentError, "#{name} accepts String or Symbol, got #{value.inspect} (#{value.class})"
    end

    def validate_worker_mode!(name, value)
      sym = value.to_sym
      return if VALID_WORKER_MODES.include?(sym)

      raise ArgumentError,
            "#{name} must be one of #{VALID_WORKER_MODES.map(&:inspect).join(', ')}, got #{value.inspect}"
    rescue NoMethodError
      raise ArgumentError,
            "#{name} accepts Symbol or String, got #{value.inspect} (#{value.class})"
    end

    def validate_error_classes!(name, value)
      raise ArgumentError, "#{name} accepts an Array of exception classes, got #{value.class}" unless value.is_a?(Array)

      value.each do |klass|
        unless klass.is_a?(Class) && klass <= Exception
          raise ArgumentError,
                "#{name} expects exception classes, got #{klass.inspect} (#{klass.class})"
        end
      end
    end

    def validate_status_symbols!(name, value)
      raise ArgumentError, "#{name} accepts an Array of status symbols, got #{value.class}" unless value.is_a?(Array)

      value.each do |status|
        unless status.is_a?(Symbol)
          raise ArgumentError,
                "#{name} expects status symbols (e.g. :resource_exhausted), got #{status.inspect} (#{status.class})"
        end
      end
    end
  end
end
