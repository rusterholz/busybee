# frozen_string_literal: true

require "active_support/gem_version"
require "active_support/notifications"
require "active_support/testing/time_helpers"
require "json"
require "tempfile"

require "busybee/credentials/oauth"

RSpec.describe Busybee::Credentials::OAuth do # rubocop:disable RSpec/SpecFilePathFormat
  include ActiveSupport::Testing::TimeHelpers

  subject do
    described_class.new(
      token_url: token_url,
      client_id: "test-client",
      client_secret: "test-secret",
      audience: "zeebe-api",
      cluster_address: "oauth.zeebe.io:443"
    )
  end

  let(:token_url) { "https://auth.example.com/oauth/token" }
  let(:access_token) { "test-token-12345" }
  let(:token_response) do
    {
      access_token: access_token,
      expires_in: 3600,
      token_type: "Bearer"
    }
  end

  # TimeHelpers resets only from Minitest's teardown, so the block undoes every
  # travel instead; frozen on a whole second, as travel lands on one.
  around { |example| freeze_time { example.run } }

  before do
    stub_request(:post, token_url).
      with(
        body: {
          "grant_type" => "client_credentials",
          "client_id" => "test-client",
          "client_secret" => "test-secret",
          "audience" => "zeebe-api"
        }
      ).
      to_return(
        status: 200,
        body: JSON.generate(token_response),
        headers: { "Content-Type" => "application/json" }
      )
  end

  describe "#grpc_channel_credentials" do
    it "returns composite GRPC credentials (TLS + OAuth)" do
      result = subject.grpc_channel_credentials
      expect(result).to be_a(GRPC::Core::ChannelCredentials)
    end

    it "fetches OAuth token when token_updater callback is invoked" do
      result = subject.send(:token_updater, nil)
      expect(result).to eq({ authorization: "Bearer #{access_token}" })
      expect(WebMock).to have_requested(:post, token_url).once
    end

    it "caches token and doesn't refetch on subsequent calls" do
      subject.send(:token_updater, nil)
      subject.send(:token_updater, nil)
      subject.send(:token_updater, nil)

      # Should only fetch once, then cache
      expect(WebMock).to have_requested(:post, token_url).once
    end
  end

  describe "token refresh behavior" do
    def at_least?(version) = ActiveSupport.gem_version >= Gem::Version.new(version)

    # The expires_in of each cache write of the token, made during the block.
    def token_writes(&)
      writes = []
      record = ->(*, payload) { writes << payload[:expires_in] if payload[:key] == subject.send(:cache_key) }
      ActiveSupport::Notifications.subscribed(record, "cache_write.active_support", &)
      writes
    end

    # Another thread's refresh, landing between the next fetch and its return.
    def refresh_concurrently_after_next_fetch
      cache = subject.send(:token_cache)
      interleaved = false
      allow(cache).to receive(:fetch).and_wrap_original do |original, *args, **kwargs, &block|
        original.call(*args, **kwargs, &block).tap do
          next if interleaved

          interleaved = true
          cache.delete(subject.send(:cache_key))
          subject.send(:token_updater, nil)
        end
      end
    end

    it "refreshes the first token by its expires_in, not the 50-minute default" do
      stub_request(:post, token_url).
        to_return(
          status: 200,
          body: JSON.generate({ access_token: "five-minute-token", expires_in: 300 }),
          headers: { "Content-Type" => "application/json" }
        )

      subject.send(:token_updater, nil)
      travel 300 - 31
      subject.send(:token_updater, nil)
      expect(WebMock).to have_requested(:post, token_url).once

      travel 1 # Total: 300 - 30
      subject.send(:token_updater, nil)
      expect(WebMock).to have_requested(:post, token_url).twice
    end

    it "keeps a token no longer than its own expires_in, whatever a concurrent refresh learned" do
      stub_request(:post, token_url).
        to_return({ status: 200, body: JSON.generate({ access_token: "sixty-second-token", expires_in: 60 }) },
                  { status: 200, body: JSON.generate({ access_token: "five-minute-token", expires_in: 300 }) },
                  { status: 200, body: JSON.generate({ access_token: "next-token", expires_in: 300 }) })
      refresh_concurrently_after_next_fetch

      subject.send(:token_updater, nil)
      travel 45

      expect(subject.send(:token_updater, nil)).not_to eq({ authorization: "Bearer sixty-second-token" })
    end

    it "never re-caches a token it read from the cache, whatever a concurrent refresh learned" do
      stub_request(:post, token_url).
        to_return({ status: 200, body: JSON.generate({ access_token: "five-minute-token", expires_in: 300 }) },
                  { status: 200, body: JSON.generate({ access_token: "ten-minute-token", expires_in: 600 }) })
      subject.send(:token_updater, nil)
      travel 250
      refresh_concurrently_after_next_fetch

      subject.send(:token_updater, nil)
      travel 100

      expect(subject.send(:token_updater, nil)).to eq({ authorization: "Bearer ten-minute-token" })
    end

    # Near-tautological: pins the write count, not an outcome. If it goes red, consider removing it over repairing it.
    it "caches a first token by its expires_in, in one write where the fetch can set the expiry (7.1 on)" do
      stub_request(:post, token_url).
        to_return(status: 200, body: JSON.generate({ access_token: "five-minute-token", expires_in: 300 }))

      writes = token_writes { subject.send(:token_updater, nil) }

      expect(writes).to eq(at_least?("7.1") ? [300 - 30] : [3000 - 30, 300 - 30])
    end

    # Near-tautological: pins the write count, not an outcome. If it goes red, consider removing it over repairing it.
    it "caches a refreshed token in one write when the cache already holds its expiry" do
      stub_request(:post, token_url).
        to_return(status: 200, body: JSON.generate({ access_token: "five-minute-token", expires_in: 300 }))
      subject.send(:token_updater, nil)
      travel 300 - 30

      expect(token_writes { subject.send(:token_updater, nil) }).to eq([300 - 30])
    end

    it "refreshes token when expired" do
      # First call fetches token
      subject.send(:token_updater, nil)
      expect(WebMock).to have_requested(:post, token_url).once

      # Simulate token expiration by advancing time past expiry
      # Token expires at Time.now + 3600, but refreshes 30s early
      travel 3600 - 29

      # Second call should trigger refresh
      subject.send(:token_updater, nil)
      expect(WebMock).to have_requested(:post, token_url).twice
    end

    it "refreshes token 30 seconds before expiry" do
      subject.send(:token_updater, nil)
      expect(WebMock).to have_requested(:post, token_url).once

      # Advance time to exactly 30s before expiry
      travel 3600 - 30

      # Should trigger refresh at this point
      subject.send(:token_updater, nil)
      expect(WebMock).to have_requested(:post, token_url).twice
    end

    it "does not refresh if token still valid" do
      subject.send(:token_updater, nil)
      expect(WebMock).to have_requested(:post, token_url).once

      # Advance time but not enough to trigger refresh (still >30s until expiry)
      travel 100

      subject.send(:token_updater, nil)
      # Should still only have one request
      expect(WebMock).to have_requested(:post, token_url).once
    end

    it "uses expires_in from token response" do
      stub_request(:post, token_url).
        to_return(
          status: 200,
          body: JSON.generate({ access_token: "short-token", expires_in: 60 }),
          headers: { "Content-Type" => "application/json" }
        )

      subject.send(:token_updater, nil)

      # Token expires in 60s, refresh at 30s, so should be valid for 29s
      travel 29
      subject.send(:token_updater, nil) # Still cached
      expect(WebMock).to have_requested(:post, token_url).once

      # But should refresh at 30s
      travel 1 # Total: 30s
      subject.send(:token_updater, nil)
      expect(WebMock).to have_requested(:post, token_url).twice
    end

    it "defaults to 50 minute expiry if expires_in not in response" do
      stub_request(:post, token_url).
        to_return(
          status: 200,
          body: JSON.generate({ access_token: "no-expiry-token" }),
          headers: { "Content-Type" => "application/json" }
        )

      subject.send(:token_updater, nil)

      # Should use default 50 minute (3000s) expiry
      travel 3000 - 31
      subject.send(:token_updater, nil) # Still cached
      expect(WebMock).to have_requested(:post, token_url).once

      travel 1 # Total: 3000 - 30
      subject.send(:token_updater, nil)
      expect(WebMock).to have_requested(:post, token_url).twice
    end
  end

  describe "certificate file support" do
    let(:cert_contents) { "-----BEGIN CERTIFICATE-----\ntest\n-----END CERTIFICATE-----" }
    let(:cert_file) do
      Tempfile.new(["cert", ".pem"]).tap do |f|
        f.write(cert_contents)
        f.close
      end
    end

    after { cert_file.unlink }

    it "accepts certificate_file parameter" do
      creds = described_class.new(
        token_url: token_url,
        client_id: "test",
        client_secret: "secret",
        audience: "api",
        certificate_file: cert_file.path
      )

      # Should not raise error
      expect { creds.grpc_channel_credentials }.not_to raise_error
    end

    it "reads certificate file when provided" do
      creds = described_class.new(
        token_url: token_url,
        client_id: "test",
        client_secret: "secret",
        audience: "api",
        certificate_file: cert_file.path
      )

      allow(File).to receive(:read).with(cert_file.path).and_return(cert_contents)
      allow(GRPC::Core::ChannelCredentials).to receive(:new).and_call_original
      allow(GRPC::Core::CallCredentials).to receive(:new).and_call_original

      creds.grpc_channel_credentials

      expect(File).to have_received(:read).with(cert_file.path)
      expect(GRPC::Core::ChannelCredentials).to have_received(:new).with(cert_contents)
    end

    it "uses system defaults when certificate_file not provided" do
      allow(GRPC::Core::ChannelCredentials).to receive(:new).and_call_original
      allow(GRPC::Core::CallCredentials).to receive(:new).and_call_original

      subject.grpc_channel_credentials

      expect(GRPC::Core::ChannelCredentials).to have_received(:new).with(no_args)
    end
  end

  describe "error handling" do
    it "raises Busybee::OAuthTokenRefreshFailed when token fetch fails with 401" do
      stub_request(:post, token_url).
        to_return(status: 401, body: "Unauthorized")

      expect { subject.send(:token_updater, nil) }.
        to raise_error(Busybee::OAuthTokenRefreshFailed, /HTTP 401/)
    end

    it "raises Busybee::OAuthTokenRefreshFailed when token fetch fails with 500" do
      stub_request(:post, token_url).
        to_return(status: 500, body: "Internal Server Error")

      expect { subject.send(:token_updater, nil) }.
        to raise_error(Busybee::OAuthTokenRefreshFailed, /HTTP 500/)
    end

    it "raises Busybee::InvalidOAuthResponse when token response is invalid JSON" do
      stub_request(:post, token_url).
        to_return(status: 200, body: "not json")

      expect { subject.send(:token_updater, nil) }.
        to raise_error(Busybee::InvalidOAuthResponse, /Invalid JSON/)
    end
  end

  describe "#cluster_address" do
    it "accepts and stores cluster_address parameter" do
      expect(subject.cluster_address).to eq("oauth.zeebe.io:443")
    end
  end

  describe "scope parameter" do
    it "includes scope in token request when provided" do
      creds = described_class.new(
        token_url: token_url,
        client_id: "test-client",
        client_secret: "test-secret",
        audience: "zeebe-api",
        scope: "Zeebe Tasklist"
      )

      request = creds.send(:build_token_request)
      body = URI.decode_www_form(request.body).to_h

      expect(body["scope"]).to eq("Zeebe Tasklist")
    end

    it "omits scope from token request when not provided" do
      creds = described_class.new(
        token_url: token_url,
        client_id: "test-client",
        client_secret: "test-secret",
        audience: "zeebe-api"
      )

      request = creds.send(:build_token_request)
      body = URI.decode_www_form(request.body).to_h

      expect(body).not_to have_key("scope")
    end
  end

  it "is a subclass of Credentials" do
    expect(described_class.superclass).to eq(Busybee::Credentials)
  end

  describe "required parameter validation" do
    let(:valid_params) do
      {
        token_url: "https://auth.example.com/token",
        client_id: "test-client",
        client_secret: "test-secret",
        audience: "zeebe-api"
      }
    end

    it "raises ArgumentError when token_url is nil" do
      expect { described_class.new(**valid_params, token_url: nil) }.
        to raise_error(ArgumentError, "token_url is required")
    end

    it "raises ArgumentError when client_id is nil" do
      expect { described_class.new(**valid_params, client_id: nil) }.
        to raise_error(ArgumentError, "client_id is required")
    end

    it "raises ArgumentError when client_secret is nil" do
      expect { described_class.new(**valid_params, client_secret: nil) }.
        to raise_error(ArgumentError, "client_secret is required")
    end

    it "raises ArgumentError when audience is nil" do
      expect { described_class.new(**valid_params, audience: nil) }.
        to raise_error(ArgumentError, "audience is required")
    end
  end
end
