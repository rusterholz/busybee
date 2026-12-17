# frozen_string_literal: true

require "active_support"
require "active_support/core_ext/object/blank"
require "rails"
require "busybee"

require "busybee/configure"
require "busybee/runner/app_boundary"
require "busybee/runtime_config"

module Busybee
  # Rails integration for Busybee.
  # Automatically configures Busybee from Rails configuration.
  #
  # @example Basic configuration
  #   config.x.busybee.cluster_address = "localhost:26500"
  #   config.x.busybee.credential_type = :insecure
  #
  # @example Camunda Cloud with Rails credentials
  #   config.x.busybee.credential_type = :camunda_cloud
  #   config.x.busybee.client_id = Rails.application.credentials.zeebe[:client_id]
  #   config.x.busybee.client_secret = Rails.application.credentials.zeebe[:client_secret]
  #   config.x.busybee.cluster_id = Rails.application.credentials.zeebe[:cluster_id]
  #   config.x.busybee.region = "bru-2"
  #
  # @example Explicit credentials object
  #   config.x.busybee.credentials = MyCustomCredentials.new(...)
  #
  class Railtie < Rails::Railtie
    # Credential parameters that can be configured via config.x.busybee.*
    CREDENTIAL_PARAMS = %i[
      cluster_address client_id client_secret cluster_id region
      token_url audience scope certificate_file
    ].freeze

    # Every config.x.busybee key the initializer below reads; any other raises at boot.
    KNOWN_KEYS = (
      %i[logger credentials credential_type] + CREDENTIAL_PARAMS + Busybee::RuntimeConfig::PROCESS_WIDE_SETTINGS +
      %i[grpc_retry_enabled grpc_retry_delay grpc_retry_errors grpc_keepalive_interval grpc_keepalive_timeout
         default_message_ttl default_fail_job_backoff default_polling_request_timeout default_job_timeout
         default_input_required default_output_required default_strict_outputs default_buffer
         default_buffer_throttle default_max_jobs default_worker_mode default_backpressure_delay
         default_max_poll_backoff backpressure_statuses shutdown_on_errors]
    ).uniq.freeze

    # Keys a release renamed or retired, each with its replacement: setting one only warns,
    # and its value isn't read.
    RETIRED_KEYS = {
      default_job_lock_timeout: :default_job_timeout,
      default_job_request_timeout: :default_polling_request_timeout,
      grpc_retry_delay_ms: :grpc_retry_delay
    }.freeze

    initializer "busybee.configure" do
      Busybee.configure do |config|
        busybee_conf = Rails.configuration.x.busybee

        # Logger: custom if set, nil if explicitly false; Rails.logger if true, or
        # by default when no logger was configured before boot
        logger = busybee_conf&.logger
        if Busybee::Railtie.unset?(logger) then config._default_logger = Rails.logger
        elsif logger == false then config.logger = nil
        elsif logger == true then config.logger = Rails.logger
        else config.logger = logger
        end

        next unless busybee_conf.presence

        Busybee::Railtie.check_keys!(busybee_conf)

        Busybee::RuntimeConfig::PROCESS_WIDE_SETTINGS.each do |field|
          value = busybee_conf.public_send(field)
          Busybee::Railtie.apply_over_cli(config, field, value) if value.present?
        end

        # Credentials: explicit object, or build from type + params
        Busybee::Railtie.configure_credentials(config, busybee_conf)

        # GRPC transport: retry + channel keepalive
        Busybee::Railtie.configure_grpc(config, busybee_conf)

        # Client API method defaults
        %i[default_message_ttl default_fail_job_backoff
           default_polling_request_timeout default_job_timeout].each do |attr|
          value = busybee_conf.public_send(attr)
          config.public_send(:"#{attr}=", value) if value.presence
        end

        # Worker defaults
        Busybee::Railtie.configure_worker_defaults(config, busybee_conf)
      end
    end

    # Each job and hook moment a runner fires runs inside the app's executor.
    initializer "busybee.app_boundary" do |app|
      Busybee::Runner::AppBoundary.wrapper = Busybee::Railtie.executor_wrapper(app.executor)
    end

    class << self
      # The executor's wrap, naming the boundary's source where wrap takes one (7.1 on).
      # @api private
      def executor_wrapper(executor)
        if executor.method(:wrap).arity.zero?
          ->(_source, &block) { executor.wrap(&block) }
        else
          ->(source, &block) { executor.wrap(source: source, &block) }
        end
      end

      # Warns of each retired key set, then refuses any key outside KNOWN_KEYS, before a
      # setting is applied; a key set to nil counts.
      # @api private
      def check_keys!(busybee_conf)
        keys = busybee_conf.keys
        (keys & RETIRED_KEYS.keys).each do |key|
          Busybee::Logging.warn(retired_key_warning(key, RETIRED_KEYS[key], busybee_conf[key]))
        end
        unknown = keys - KNOWN_KEYS - RETIRED_KEYS.keys
        raise ArgumentError, unknown_keys_message(unknown) if unknown.any?
      end

      # @api private
      def retired_key_warning(key, replacement, value)
        "Ignoring config.x.busybee.#{key} (#{value.inspect}): renamed to config.x.busybee.#{replacement}"
      end

      # @api private
      def unknown_keys_message(keys)
        "Unrecognized #{keys.one? ? 'key' : 'keys'}: #{keys.map { |key| "config.x.busybee.#{key}" }.join(', ')}"
      end

      # Applies a process-wide setting, saying so when it replaces what the busybee command applied.
      # @api private
      def apply_over_cli(config, field, value)
        source, replaced = config._cli_source(field)
        naming_key(field) { config.public_send(:"#{field}=", value) }
        applied = config.public_send(field)
        return if source.nil? || config._same_setting?(applied, replaced)

        Busybee::Logging.info("Overriding #{source} #{replaced.inspect} " \
                              "with config.x.busybee.#{field} #{applied.inspect}")
      end

      # A setter's refusal of field, its message led by the config.x.busybee key.
      # @api private
      def naming_key(field)
        yield
      rescue ArgumentError => e
        raise unless e.message.start_with?("#{field} ")

        raise ArgumentError, "config.x.busybee.#{e.message}", cause: nil
      end

      # The guard for a key where false is a value, which presence would drop: nil
      # and a blank String leave the key unset, as presence does everywhere else.
      # @api private
      def unset?(value) = value.nil? || (value.is_a?(String) && value.blank?)

      # @api private
      def apply_unless_unset(config, busybee_conf, attr)
        value = busybee_conf.public_send(attr)
        config.public_send(:"#{attr}=", value) unless unset?(value)
      end

      # A toggle, read as Configure.boolean_from reads one ("false" from ENV is false).
      # @api private
      def apply_boolean(config, busybee_conf, attr)
        value = Busybee::Configure.boolean_from(busybee_conf.public_send(attr))
        config.public_send(:"#{attr}=", value) unless value.nil?
      end

      # @api private
      def configure_grpc(config, busybee_conf)
        apply_boolean(config, busybee_conf, :grpc_retry_enabled)
        config.grpc_retry_delay = busybee_conf.grpc_retry_delay if busybee_conf.grpc_retry_delay.presence
        config.grpc_retry_errors = Array(busybee_conf.grpc_retry_errors) if busybee_conf.grpc_retry_errors.presence
        %i[grpc_keepalive_interval grpc_keepalive_timeout].each do |attr|
          apply_unless_unset(config, busybee_conf, attr)
        end
      end

      # @api private
      def configure_worker_defaults(config, busybee_conf)
        %i[default_input_required default_output_required default_strict_outputs default_buffer].each do |attr|
          apply_boolean(config, busybee_conf, attr)
        end
        apply_unless_unset(config, busybee_conf, :default_buffer_throttle)
        %i[default_max_jobs default_worker_mode default_backpressure_delay default_max_poll_backoff].each do |attr|
          value = busybee_conf.public_send(attr)
          config.public_send(:"#{attr}=", value) if value.presence
        end
        config.backpressure_statuses = busybee_conf.backpressure_statuses if busybee_conf.backpressure_statuses.present?
        config.shutdown_on_errors = busybee_conf.shutdown_on_errors if busybee_conf.shutdown_on_errors.presence
      end

      # An explicit credentials object, else credentials built from type + params
      # (or autodetected from params alone).
      # @api private
      def configure_credentials(config, busybee_conf)
        if busybee_conf.credentials.is_a?(Busybee::Credentials)
          config.credentials = busybee_conf.credentials
          return
        end

        credential_type = busybee_conf.credential_type.presence
        credential_params = extract_credential_params(busybee_conf)

        naming_key(:credential_type) { config.credential_type = credential_type } if credential_type
        config.credentials = Busybee::Credentials.build(**credential_params) if credential_params.any?
      end

      # @api private
      def extract_credential_params(busybee_conf)
        CREDENTIAL_PARAMS.each_with_object({}) do |param, hash|
          value = busybee_conf.public_send(param)
          hash[param] = value unless value.to_s.blank? # to_s: a Pathname's blank? asks the filesystem
        end
      end
    end
  end
end
