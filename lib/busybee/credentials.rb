# frozen_string_literal: true

require "active_support/core_ext/object/blank"

require "busybee/durations"
require "busybee/error"
require "busybee/grpc"

module Busybee
  # Base class for credentials. Defines interface for all credential types.
  #
  # Credentials objects are responsible for:
  # - Knowing which cluster address to connect to
  # - Providing gRPC channel credentials for authentication
  # - Creating and memoizing gRPC stub instances
  #
  # Subclasses must implement #grpc_channel_credentials.
  #
  # @example Direct stub access
  #   credentials = Busybee::Credentials::Insecure.new
  #   stub = credentials.grpc_stub
  #   response = stub.topology(Busybee::GRPC::TopologyRequest.new)
  #
  class Credentials
    attr_reader :cluster_address

    class << self
      # Factory method to build appropriate credentials based on configuration.
      #
      # First checks Busybee.credential_type for explicit type selection.
      # If not set, autodetects credential type based on which keys are present in params.
      # If no keys are given in params, attempts to load them from environment vars.
      # CLUSTER_ADDRESS is not among them: an address left nil resolves through
      # Busybee.cluster_address, which puts configuration ahead of the env.
      #
      # @param cluster_address [String, nil] Override cluster address
      # @param params [Hash] Configuration parameters (keys inform credential type selection)
      # @option params [Boolean] :insecure Use insecure connection (no TLS, no auth)
      # @return [Credentials] Appropriate credentials instance
      #
      # @example Insecure for local development
      #   Credentials.build(insecure: true)
      #
      # @example With explicit type configuration
      #   Busybee.credential_type = :insecure
      #   Credentials.build  # Uses configured type
      #
      def build(cluster_address: nil, **params)
        params = extract_possible_credential_params_from_env if params.empty?

        case Busybee.credential_type
        when :insecure
          build_insecure(cluster_address: cluster_address, **params)
        when :tls
          build_tls(cluster_address: cluster_address, **params)
        when :oauth
          build_oauth(cluster_address: cluster_address, **params)
        when :camunda_cloud
          build_camunda_cloud(cluster_address: cluster_address, **params)
        else
          autodetect_credentials(cluster_address: cluster_address, **params)
        end
      end

      private

      # Autodetects credential type based on provided parameters.
      # As new credential types are added, extend this method with detection logic.
      #
      # @raise [Busybee::CannotDetectCredentials] if params are present but don't match
      #   any known credential type pattern
      def autodetect_credentials(cluster_address: nil, **params)
        if tls_keys?(params)
          build_tls(cluster_address: cluster_address, **params)
        elsif oauth_keys?(params)
          build_oauth(cluster_address: cluster_address, **params)
        elsif camunda_cloud_keys?(params)
          build_camunda_cloud(cluster_address: cluster_address, **params)
        elsif insecure_fallback_allowed?(params)
          build_insecure(cluster_address: cluster_address, **params)
        else
          raise Busybee::CannotDetectCredentials,
                "Cannot detect credential type from provided params: #{params.keys.join(', ')}. " \
                "Set Busybee.credential_type explicitly or provide complete params for a credential type."
        end
      end

      # Insecure fallback is only allowed when no credential params were provided,
      # or when `insecure: true` is the only param.
      def insecure_fallback_allowed?(params)
        params.empty? || params == { insecure: true }
      end

      def id_and_secret?(params)
        params[:client_id] && params[:client_secret]
      end

      def tls_keys?(params)
        !id_and_secret?(params) && (params[:certificate_file] || params[:tls])
      end

      def oauth_keys?(params)
        id_and_secret?(params) && params[:token_url] && params[:audience]
      end

      def camunda_cloud_keys?(params)
        id_and_secret?(params) && params[:cluster_id] && params[:region]
      end

      def build_insecure(cluster_address: nil, **_)
        Insecure.new(cluster_address: cluster_address)
      end

      def build_tls(cluster_address: nil, certificate_file: nil, **_)
        TLS.new(cluster_address: cluster_address, certificate_file: certificate_file)
      end

      def build_oauth( # rubocop:disable Metrics/ParameterLists
        cluster_address: nil,
        token_url: nil,
        client_id: nil,
        client_secret: nil,
        audience: nil,
        scope: nil,
        certificate_file: nil,
        **_
      )
        OAuth.new(
          cluster_address: cluster_address,
          token_url: token_url,
          client_id: client_id,
          client_secret: client_secret,
          audience: audience,
          scope: scope,
          certificate_file: certificate_file
        )
      end

      # Takes no cluster_address: CamundaCloud derives it from cluster_id and region.
      def build_camunda_cloud(client_id: nil, client_secret: nil, cluster_id: nil, region: nil, scope: nil, **_) # rubocop:disable Metrics/ParameterLists
        CamundaCloud.new(
          client_id: client_id,
          client_secret: client_secret,
          cluster_id: cluster_id,
          region: region,
          scope: scope
        )
      end

      # build's params when the caller gave none, for autodetection to choose a type
      # from; a blank variable counts as unset.
      def extract_possible_credential_params_from_env
        {
          client_id: ENV.fetch("CAMUNDA_CLIENT_ID", nil), # Camunda Cloud, and OAuth's id and secret
          client_secret: ENV.fetch("CAMUNDA_CLIENT_SECRET", nil),
          cluster_id: ENV.fetch("CAMUNDA_CLUSTER_ID", nil),
          region: ENV.fetch("CAMUNDA_CLUSTER_REGION", nil),
          token_url: ENV.fetch("ZEEBE_TOKEN_URL", nil), # OAuth
          audience: ENV.fetch("ZEEBE_AUDIENCE", nil),
          scope: ENV.fetch("ZEEBE_SCOPE", nil),
          certificate_file: ENV.fetch("ZEEBE_CERTIFICATE_FILE", nil) # TLS
        }.reject { |_, value| value.blank? }
      end
    end

    # @param cluster_address [String, nil] Zeebe cluster address (host:port)
    #   If nil, falls back to Busybee.cluster_address
    def initialize(cluster_address: nil)
      @cluster_address = cluster_address || Busybee.cluster_address
    end

    # Returns a ready-to-use gRPC stub for the Zeebe Gateway API.
    # The stub is memoized internally - callers should not cache it themselves.
    # For credentials that handle token refresh (like OAuth), this ensures
    # the stub can be replaced transparently when tokens are refreshed.
    #
    # @return [Busybee::GRPC::Gateway::Stub]
    def grpc_stub
      @grpc_stub ||= Busybee::GRPC::Gateway::Stub.new(
        cluster_address, grpc_channel_credentials, channel_args: keepalive_channel_args
      )
    end

    # Returns gRPC channel credentials for authentication.
    # Subclasses must implement this method.
    #
    # @return [Symbol, GRPC::Core::ChannelCredentials]
    #   - :this_channel_is_insecure for insecure connections
    #   - GRPC::Core::ChannelCredentials for TLS/OAuth
    def grpc_channel_credentials
      raise NotImplementedError, "#{self.class} must implement #grpc_channel_credentials"
    end

    private

    # Not user-tunable: pinned to the values keepalive needs to work.
    # permit_without_calls lets pings flow with no RPC in flight (parity with other
    # Zeebe clients; the open stream already counts as one). max_pings_without_data 0
    # is load-bearing: its default (2) makes the core stop pinging after two pings
    # with no data written, which is exactly an idle activation stream, so keepalive
    # would silently disarm itself in the one scenario it exists for.
    KEEPALIVE_PERMIT_WITHOUT_CALLS = 1
    KEEPALIVE_MAX_PINGS_WITHOUT_DATA = 0
    private_constant :KEEPALIVE_PERMIT_WITHOUT_CALLS, :KEEPALIVE_MAX_PINGS_WITHOUT_DATA

    # HTTP/2 keepalive channel args from the gem-level knobs, or {} when disabled.
    # Both knobs false disables it; exactly one false is an incoherent half-config
    # and raises. Resolved here (stub-build time) rather than in the setters, which
    # are assigned one at a time during configure and would cross-check too early.
    # The timeout goes out twice: on grpc 1.81.1, 1.85.0 and 1.86.0, a frozen peer
    # failed calls after interval + http2.ping_timeout_ms (default 60 s), whatever
    # keepalive_timeout_ms said.
    def keepalive_channel_args
      interval = Busybee.grpc_keepalive_interval
      timeout = Busybee.grpc_keepalive_timeout
      return {} if interval == false && timeout == false

      if interval == false || timeout == false
        raise ArgumentError,
              "grpc_keepalive_interval and grpc_keepalive_timeout must both be set or both be false; " \
              "got interval=#{interval.inspect}, timeout=#{timeout.inspect}"
      end

      timeout_ms = Busybee::Durations.milliseconds_from(timeout)
      { "grpc.keepalive_time_ms" => Busybee::Durations.milliseconds_from(interval),
        "grpc.keepalive_timeout_ms" => timeout_ms,
        "grpc.http2.ping_timeout_ms" => timeout_ms,
        "grpc.keepalive_permit_without_calls" => KEEPALIVE_PERMIT_WITHOUT_CALLS,
        "grpc.http2.max_pings_without_data" => KEEPALIVE_MAX_PINGS_WITHOUT_DATA }
    end
  end
end

require "busybee/credentials/insecure"
require "busybee/credentials/oauth"
require "busybee/credentials/tls"
