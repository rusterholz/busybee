# frozen_string_literal: true

require "active_support/core_ext/numeric/time"
require "logger"
require "open3"
require "rbconfig"
require "stringio"

RSpec.describe Busybee do
  describe "cold load" do
    # A pristine subprocess (bundler load paths only, nothing required) is how
    # CI first touches the gem. Guards Active Support's cherry-pick contract:
    # active_support itself must load before any core_ext/duration piece, on
    # every AS in the support matrix — not just whichever the dev lock holds.
    it "loads standalone without a preloaded Active Support" do
      _stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-e", 'require "busybee"')
      expect(status).to be_success, "cold require of busybee failed:\n#{stderr}"
    end
  end

  shared_examples "a duration config setter" do |setter, getter, default_const|
    around do |example|
      original = described_class.instance_variable_get(:"@#{getter}")
      example.run
      described_class.public_send(:"#{setter}=", original)
    end

    it "defaults to #{default_const}" do
      described_class.public_send(:"#{setter}=", nil)
      expect(described_class.public_send(getter)).to eq(Busybee::Defaults.const_get(default_const))
    end

    it "accepts an Integer" do
      described_class.public_send(:"#{setter}=", 42_000)
      expect(described_class.public_send(getter)).to eq(42_000)
    end

    it "accepts an ActiveSupport::Duration and returns it as-is" do
      duration = 30.seconds
      described_class.public_send(:"#{setter}=", duration)
      expect(described_class.public_send(getter)).to be(duration)
      expect(described_class.public_send(getter)).to be_a(ActiveSupport::Duration)
    end

    it "coerces a numeric String to Integer" do
      described_class.public_send(:"#{setter}=", "5000")
      expect(described_class.public_send(getter)).to eq(5000)
    end

    # Fractions used to be rounded off here, with a warning, on the theory that
    # every duration ends up an integer on the wire. They do — but that is the
    # wire's business, and rounding at the setter meant the one knob whose
    # sub-millisecond values matter had to opt out of this contract entirely.
    it "keeps the fraction of a decimal String" do
      described_class.public_send(:"#{setter}=", "5000.7")
      expect(described_class.public_send(getter)).to eq(5000.7)
    end

    it "accepts a Float as given" do
      described_class.public_send(:"#{setter}=", 5000.5)
      expect(described_class.public_send(getter)).to eq(5000.5)
    end

    it "rejects a non-numeric String" do
      expect { described_class.public_send(:"#{setter}=", "five seconds") }.to raise_error(
        ArgumentError, /#{setter}.*non-numeric String/
      )
    end

    it "rejects other types" do
      expect { described_class.public_send(:"#{setter}=", Object.new) }.to raise_error(
        ArgumentError, /#{setter}.*got Object/
      )
    end

    it "resets to default when set to nil" do
      described_class.public_send(:"#{setter}=", 99_999)
      described_class.public_send(:"#{setter}=", nil)
      expect(described_class.public_send(getter)).to eq(Busybee::Defaults.const_get(default_const))
    end
  end

  it "has a version number" do
    expect(Busybee::VERSION).not_to be_nil
  end

  describe ".configure" do
    it "yields self for configuration" do
      expect { |b| described_class.configure(&b) }.to yield_with_args(described_class)
    end
  end

  describe ".cluster_address" do
    around do |example|
      original = described_class.instance_variable_get(:@cluster_address)
      example.run
      described_class.cluster_address = original
    end

    it "returns configured cluster address" do
      described_class.cluster_address = "custom:26500"
      expect(described_class.cluster_address).to eq("custom:26500")
    end

    it "falls back to CLUSTER_ADDRESS env var" do
      described_class.cluster_address = nil
      allow(ENV).to receive(:fetch).with("CLUSTER_ADDRESS", anything).and_return("env:26500")
      expect(described_class.cluster_address).to eq("env:26500")
    end

    it "falls back to localhost:26500" do
      described_class.cluster_address = nil
      allow(ENV).to receive(:fetch).with("CLUSTER_ADDRESS", anything).and_return(nil)
      expect(described_class.cluster_address).to eq("localhost:26500")
    end

    it "falls back to localhost:26500 when CLUSTER_ADDRESS is empty" do
      described_class.cluster_address = nil
      allow(ENV).to receive(:fetch).with("CLUSTER_ADDRESS", anything).and_return("")
      expect(described_class.cluster_address).to eq("localhost:26500")
    end

    it "accepts a Symbol and coerces to String" do
      described_class.cluster_address = :"custom:26500"
      expect(described_class.cluster_address).to eq("custom:26500")
    end

    it "rejects non-String/Symbol types" do
      expect { described_class.cluster_address = 12_345 }.to raise_error(ArgumentError, /cluster_address/)
    end
  end

  describe ".worker_name" do
    around do |example|
      original = described_class.instance_variable_get(:@worker_name)
      example.run
      described_class.worker_name = original
    end

    it "returns configured worker name" do
      described_class.worker_name = "my-custom-worker"
      allow(ENV).to receive(:[]).with("BUSYBEE_WORKER_NAME").and_return("env-worker")
      allow(Socket).to receive(:gethostname).and_return("hostname")

      expect(described_class.worker_name).to eq("my-custom-worker")
    end

    it "falls back to BUSYBEE_WORKER_NAME env var" do
      described_class.worker_name = nil
      allow(ENV).to receive(:[]).with("BUSYBEE_WORKER_NAME").and_return("env-worker")
      allow(Socket).to receive(:gethostname).and_return("hostname")

      expect(described_class.worker_name).to eq("env-worker")
    end

    it "falls back to hostname when BUSYBEE_WORKER_NAME not set" do
      described_class.worker_name = nil
      allow(ENV).to receive(:[]).with("BUSYBEE_WORKER_NAME").and_return(nil)
      allow(Socket).to receive(:gethostname).and_return("my-hostname")

      expect(described_class.worker_name).to eq("my-hostname")
    end

    it "falls back to hostname when BUSYBEE_WORKER_NAME is empty" do
      described_class.worker_name = nil
      allow(ENV).to receive(:[]).with("BUSYBEE_WORKER_NAME").and_return("")
      allow(Socket).to receive(:gethostname).and_return("my-hostname")

      expect(described_class.worker_name).to eq("my-hostname")
    end

    it "falls back to busybee-worker when hostname fails" do
      described_class.worker_name = nil
      allow(ENV).to receive(:[]).with("BUSYBEE_WORKER_NAME").and_return(nil)
      allow(Socket).to receive(:gethostname).and_raise(StandardError, "hostname failed")

      expect(described_class.worker_name).to eq("busybee-worker")
    end

    it "accepts a Symbol and coerces to String" do
      described_class.worker_name = :my_worker
      expect(described_class.worker_name).to eq("my_worker")
    end

    it "rejects non-String/Symbol types" do
      expect { described_class.worker_name = 12_345 }.to raise_error(ArgumentError, /worker_name/)
    end
  end

  describe ".logger" do
    around do |example|
      original = described_class.instance_variable_get(:@logger)
      example.run
      described_class.logger = original
    end

    it "can be set to a custom logger" do
      custom_logger = Logger.new($stdout)
      described_class.logger = custom_logger
      expect(described_class.logger).to be(custom_logger)
    end

    it "defaults to nil (no logging)" do
      described_class.logger = nil
      expect(described_class.logger).to be_nil
    end

    context "with a default logger" do
      let(:default_logger) { Logger.new(StringIO.new) }

      before { described_class.instance_variable_set(:@logger_configured, nil) }

      it "uses the default while no logger is configured" do
        described_class.instance_variable_set(:@logger, nil)
        described_class._default_logger = default_logger
        expect(described_class.logger).to be(default_logger)
      end

      it "lets a later default replace an earlier one" do
        described_class._default_logger = Logger.new(StringIO.new)
        described_class._default_logger = default_logger
        expect(described_class.logger).to be(default_logger)
      end

      it "keeps a configured logger over the default" do
        configured = Logger.new(StringIO.new)
        described_class.logger = configured
        described_class._default_logger = default_logger
        expect(described_class.logger).to be(configured)
      end

      it "keeps a configured nil over the default" do
        described_class.logger = nil
        described_class._default_logger = default_logger
        expect(described_class.logger).to be_nil
      end

      it "gives way to a logger configured after it" do
        configured = Logger.new(StringIO.new)
        described_class._default_logger = default_logger
        described_class.logger = configured
        expect(described_class.logger).to be(configured)
      end
    end
  end

  describe ".grpc_retry_enabled" do
    around do |example|
      original = described_class.instance_variable_get(:@grpc_retry_enabled)
      example.run
      described_class.grpc_retry_enabled = original
    end

    it "defaults to false" do
      described_class.grpc_retry_enabled = nil
      expect(described_class.grpc_retry_enabled).to be(false)
    end

    it "can be set to true" do
      described_class.grpc_retry_enabled = true
      expect(described_class.grpc_retry_enabled).to be(true)
    end

    it "rejects non-boolean values" do
      expect { described_class.grpc_retry_enabled = "true" }.to raise_error(ArgumentError, /grpc_retry_enabled/)
      expect { described_class.grpc_retry_enabled = 1 }.to raise_error(ArgumentError, /grpc_retry_enabled/)
    end
  end

  describe ".grpc_retry_delay" do
    it_behaves_like "a duration config setter", :grpc_retry_delay, :grpc_retry_delay,
                    :DEFAULT_GRPC_RETRY_DELAY_MS
  end

  # The keepalive knobs are ordinary duration configs (nil resets to default) with
  # one addition: an explicit false disables keepalive. false is deliberately NOT
  # nil — nil keeps the sibling-wide "reset to default" meaning.
  shared_examples "a keepalive duration config" do |setter|
    around do |example|
      original = described_class.instance_variable_get(:"@#{setter}")
      example.run
      described_class.instance_variable_set(:"@#{setter}", original)
    end

    it "accepts false to disable keepalive" do
      described_class.public_send(:"#{setter}=", false)
      expect(described_class.public_send(setter)).to be(false)
    end

    it "keeps false distinct from nil (nil still resets to the default)" do
      described_class.public_send(:"#{setter}=", false)
      described_class.public_send(:"#{setter}=", nil)
      expect(described_class.public_send(setter)).to be_a(Integer)
    end
  end

  describe ".grpc_keepalive_interval" do
    it_behaves_like "a duration config setter", :grpc_keepalive_interval, :grpc_keepalive_interval,
                    :DEFAULT_KEEPALIVE_INTERVAL_MS
    it_behaves_like "a keepalive duration config", :grpc_keepalive_interval
  end

  describe ".grpc_keepalive_timeout" do
    it_behaves_like "a duration config setter", :grpc_keepalive_timeout, :grpc_keepalive_timeout,
                    :DEFAULT_KEEPALIVE_TIMEOUT_MS
    it_behaves_like "a keepalive duration config", :grpc_keepalive_timeout
  end

  describe ".grpc_retry_errors" do
    around do |example|
      original = described_class.instance_variable_get(:@grpc_retry_errors)
      example.run
      described_class.grpc_retry_errors = original
    end

    it "defaults to common transient errors" do
      described_class.grpc_retry_errors = nil
      expect(described_class.grpc_retry_errors).to contain_exactly(
        GRPC::Unavailable,
        GRPC::DeadlineExceeded,
        GRPC::ResourceExhausted
      )
    end

    it "accepts an Array of exception classes" do
      described_class.grpc_retry_errors = [GRPC::Unavailable]
      expect(described_class.grpc_retry_errors).to eq([GRPC::Unavailable])
    end

    it "rejects a non-Array" do
      expect { described_class.grpc_retry_errors = GRPC::Unavailable }.to raise_error(
        ArgumentError, /grpc_retry_errors.*Array/
      )
    end

    it "rejects Array elements that are not exception classes" do
      expect { described_class.grpc_retry_errors = [String] }.to raise_error(
        ArgumentError, /grpc_retry_errors.*exception classes/
      )
    end

    it "resets to default when set to nil" do
      described_class.grpc_retry_errors = [GRPC::Unavailable]
      described_class.grpc_retry_errors = nil
      expect(described_class.grpc_retry_errors).to contain_exactly(
        GRPC::Unavailable, GRPC::DeadlineExceeded, GRPC::ResourceExhausted
      )
    end
  end

  describe ".backpressure_statuses" do
    around do |example|
      original = described_class.instance_variable_get(:@backpressure_statuses)
      example.run
      described_class.backpressure_statuses = original
    end

    it "defaults to resource_exhausted" do
      described_class.backpressure_statuses = nil
      expect(described_class.backpressure_statuses).to eq(%i[resource_exhausted])
    end

    it "accepts an Array of gRPC status symbols" do
      described_class.backpressure_statuses = %i[resource_exhausted unavailable]
      expect(described_class.backpressure_statuses).to eq(%i[resource_exhausted unavailable])
    end

    it "rejects a non-Array" do
      expect { described_class.backpressure_statuses = :resource_exhausted }.to raise_error(
        ArgumentError, /backpressure_statuses.*Array/
      )
    end

    it "rejects Array elements that are not symbols" do
      expect { described_class.backpressure_statuses = ["resource_exhausted"] }.to raise_error(
        ArgumentError, /backpressure_statuses.*status symbols/
      )
    end

    it "resets to default when set to nil" do
      described_class.backpressure_statuses = %i[unavailable]
      described_class.backpressure_statuses = nil
      expect(described_class.backpressure_statuses).to eq(%i[resource_exhausted])
    end
  end

  describe ".default_message_ttl" do
    it_behaves_like "a duration config setter", :default_message_ttl, :default_message_ttl,
                    :DEFAULT_MESSAGE_TTL_MS
  end

  describe ".default_fail_job_backoff" do
    it_behaves_like "a duration config setter", :default_fail_job_backoff, :default_fail_job_backoff,
                    :DEFAULT_FAIL_JOB_BACKOFF_MS
  end

  describe ".default_polling_request_timeout" do
    it_behaves_like "a duration config setter", :default_polling_request_timeout, :default_polling_request_timeout,
                    :DEFAULT_POLLING_REQUEST_TIMEOUT_MS
  end

  describe ".default_job_timeout" do
    it_behaves_like "a duration config setter", :default_job_timeout, :default_job_timeout,
                    :DEFAULT_JOB_TIMEOUT_MS
  end

  describe ".default_backpressure_delay" do
    it_behaves_like "a duration config setter", :default_backpressure_delay, :default_backpressure_delay,
                    :DEFAULT_BACKPRESSURE_DELAY_MS
  end

  describe ".default_max_poll_backoff" do
    it_behaves_like "a duration config setter", :default_max_poll_backoff, :default_max_poll_backoff,
                    :DEFAULT_MAX_POLL_BACKOFF_MS

    it "warns when set under a second" do
      allow(Busybee::Logging).to receive(:warn)
      original = described_class.instance_variable_get(:@default_max_poll_backoff)
      described_class.default_max_poll_backoff = 500
      described_class.default_max_poll_backoff = original

      expect(Busybee::Logging).to have_received(:warn).with(/default_max_poll_backoff.*500ms/)
    end

    it "rejects zero and negatives, which would poll without pause" do
      [0, -1, 0.seconds, "0"].each do |value|
        expect { described_class.default_max_poll_backoff = value }.
          to raise_error(ArgumentError, /default_max_poll_backoff must be positive/)
      end
    end
  end

  describe ".shutdown_wait_timeout" do
    it_behaves_like "a duration config setter", :shutdown_wait_timeout, :shutdown_wait_timeout,
                    :DEFAULT_SHUTDOWN_WAIT_TIMEOUT_MS

    it "warns when set under a second" do
      allow(Busybee::Logging).to receive(:warn)
      original = described_class.instance_variable_get(:@shutdown_wait_timeout)
      described_class.shutdown_wait_timeout = 500
      described_class.shutdown_wait_timeout = original

      expect(Busybee::Logging).to have_received(:warn).with(/shutdown_wait_timeout.*500ms/)
    end
  end

  describe ".default_max_jobs" do
    around do |example|
      original = described_class.instance_variable_get(:@default_max_jobs)
      example.run
      described_class.default_max_jobs = original
    end

    it "defaults to 25" do
      described_class.default_max_jobs = nil
      expect(described_class.default_max_jobs).to eq(25)
    end

    it "accepts a positive Integer" do
      described_class.default_max_jobs = 50
      expect(described_class.default_max_jobs).to eq(50)
    end

    it "coerces a numeric String to Integer" do
      described_class.default_max_jobs = "100"
      expect(described_class.default_max_jobs).to eq(100)
    end

    it "rejects zero" do
      expect { described_class.default_max_jobs = 0 }.to raise_error(ArgumentError, /must be positive/)
    end

    it "rejects negative values" do
      expect { described_class.default_max_jobs = -1 }.to raise_error(ArgumentError, /must be positive/)
    end

    it "rejects non-Integer types" do
      expect { described_class.default_max_jobs = 5.5 }.to raise_error(ArgumentError, /default_max_jobs/)
    end

    it "resets to default when set to nil" do
      described_class.default_max_jobs = 50
      described_class.default_max_jobs = nil
      expect(described_class.default_max_jobs).to eq(25)
    end
  end

  describe ".default_input_required" do
    around do |example|
      original = described_class.instance_variable_get(:@default_input_required)
      example.run
      described_class.default_input_required = original
    end

    it "defaults to true" do
      described_class.default_input_required = nil
      expect(described_class.default_input_required).to be(true)
    end

    it "can be set to false" do
      described_class.default_input_required = false
      expect(described_class.default_input_required).to be(false)
    end

    it "rejects non-boolean values" do
      expect { described_class.default_input_required = "true" }.to raise_error(ArgumentError, /default_input_required/)
    end
  end

  describe ".default_output_required" do
    around do |example|
      original = described_class.instance_variable_get(:@default_output_required)
      example.run
      described_class.default_output_required = original
    end

    it "defaults to true" do
      described_class.default_output_required = nil
      expect(described_class.default_output_required).to be(true)
    end

    it "can be set to false" do
      described_class.default_output_required = false
      expect(described_class.default_output_required).to be(false)
    end

    it "rejects non-boolean values" do
      expect { described_class.default_output_required = 0 }.to raise_error(ArgumentError, /default_output_required/)
    end
  end

  describe ".default_strict_outputs" do
    around do |example|
      original = described_class.instance_variable_get(:@default_strict_outputs)
      example.run
      described_class.default_strict_outputs = original
    end

    it "defaults to true" do
      described_class.default_strict_outputs = nil
      expect(described_class.default_strict_outputs).to be(true)
    end

    it "can be set to false" do
      described_class.default_strict_outputs = false
      expect(described_class.default_strict_outputs).to be(false)
    end

    it "rejects non-boolean values" do
      expect { described_class.default_strict_outputs = "true" }.to raise_error(ArgumentError, /default_strict_outputs/)
    end

    it "allows setting to nil explicitly" do
      described_class.default_strict_outputs = false
      described_class.default_strict_outputs = nil
      expect(described_class.default_strict_outputs).to be(true)
    end
  end

  describe ".default_buffer" do
    around do |example|
      original = described_class.instance_variable_get(:@default_buffer)
      example.run
      described_class.default_buffer = original
    end

    it "defaults to true" do
      described_class.default_buffer = nil
      expect(described_class.default_buffer).to be(true)
    end

    it "can be set to false" do
      described_class.default_buffer = false
      expect(described_class.default_buffer).to be(false)
    end

    it "rejects non-boolean values" do
      expect { described_class.default_buffer = "true" }.to raise_error(ArgumentError, /default_buffer/)
    end
  end

  describe ".default_buffer_throttle" do
    around do |example|
      original = described_class.instance_variable_get(:@default_buffer_throttle)
      example.run
      described_class.default_buffer_throttle = original
    end

    it "defaults to false (no throttling)" do
      described_class.default_buffer_throttle = nil
      expect(described_class.default_buffer_throttle).to be(false)
    end

    it "can be set to an integer" do
      described_class.default_buffer_throttle = 5
      expect(described_class.default_buffer_throttle).to eq(5)
    end

    it "can be set to a float for sub-millisecond precision" do
      described_class.default_buffer_throttle = 0.5
      expect(described_class.default_buffer_throttle).to eq(0.5)
    end

    it "preserves 0 (minimal throttle via sleep(0))" do
      described_class.default_buffer_throttle = 0
      expect(described_class.default_buffer_throttle).to eq(0)
    end

    it "coerces true to 0" do
      described_class.default_buffer_throttle = true
      expect(described_class.default_buffer_throttle).to eq(0)
    end

    it "coerces false to false" do
      described_class.default_buffer_throttle = false
      # false is falsy, so reader falls through to default (which is also false)
      expect(described_class.default_buffer_throttle).to be(false)
    end

    it "coerces a numeric String to Float" do
      described_class.default_buffer_throttle = "5.5"
      expect(described_class.default_buffer_throttle).to eq(5.5)
    end

    it "rejects negative values" do
      expect { described_class.default_buffer_throttle = -1 }.to raise_error(ArgumentError, /non-negative/)
    end

    it "rejects non-numeric Strings" do
      expect do
        described_class.default_buffer_throttle = "fast"
      end.to raise_error(ArgumentError, /default_buffer_throttle/)
    end

    it "rejects other types" do
      expect { described_class.default_buffer_throttle = Object.new }.
        to raise_error(ArgumentError, /default_buffer_throttle/)
    end

    it "resets to default when set to nil" do
      described_class.default_buffer_throttle = 5
      described_class.default_buffer_throttle = nil
      expect(described_class.default_buffer_throttle).to be(false)
    end
  end

  describe ".default_worker_mode" do
    around do |example|
      original = described_class.instance_variable_get(:@default_worker_mode)
      example.run
      described_class.default_worker_mode = original
    end

    it "defaults to :hybrid" do
      described_class.default_worker_mode = nil
      expect(described_class.default_worker_mode).to be(:hybrid)
    end

    it "accepts a valid Symbol" do
      described_class.default_worker_mode = :polling
      expect(described_class.default_worker_mode).to be(:polling)
    end

    it "accepts a valid String and coerces to Symbol" do
      described_class.default_worker_mode = "streaming"
      expect(described_class.default_worker_mode).to be(:streaming)
    end

    it "rejects an invalid mode" do
      expect { described_class.default_worker_mode = :turbo }.to raise_error(
        ArgumentError, /default_worker_mode.*:polling.*:streaming.*:hybrid/
      )
    end

    it "rejects non-String/Symbol types" do
      expect { described_class.default_worker_mode = 42 }.to raise_error(ArgumentError, /default_worker_mode/)
    end
  end

  describe ".shutdown_on_errors" do
    around do |example|
      original = described_class.instance_variable_get(:@shutdown_on_errors)
      example.run
      described_class.instance_variable_set(:@shutdown_on_errors, original)
    end

    it "defaults to empty array" do
      described_class.instance_variable_set(:@shutdown_on_errors, nil)
      expect(described_class.shutdown_on_errors).to eq([])
    end

    it "accepts an Array of exception classes" do
      described_class.shutdown_on_errors = [RuntimeError, ArgumentError]
      expect(described_class.shutdown_on_errors).to eq([RuntimeError, ArgumentError])
    end

    it "coerces a single exception class to an Array" do
      described_class.shutdown_on_errors = RuntimeError
      expect(described_class.shutdown_on_errors).to eq([RuntimeError])
    end

    it "rejects non-exception classes in the Array" do
      expect { described_class.shutdown_on_errors = [String] }.to raise_error(
        ArgumentError, /shutdown_on_errors.*StandardError/
      )
    end

    it "rejects non-StandardError exception classes (e.g., Interrupt)" do
      expect { described_class.shutdown_on_errors = [Interrupt] }.to raise_error(
        ArgumentError, /shutdown_on_errors.*StandardError/
      )
    end

    it "rejects Shutdown itself, which stops the worker without an entry" do
      expect { described_class.shutdown_on_errors = [Busybee::Worker::Shutdown] }.to raise_error(
        ArgumentError, /shutdown_on_errors doesn't accept Busybee::Worker::Shutdown: it stops the worker wherever/
      )
    end

    it "rejects Busybee::GRPC::Error and its subclasses, saying why" do
      stub_const("GatewayFlake", Class.new(Busybee::GRPC::Error))

      aggregate_failures do
        [Busybee::GRPC::Error, GatewayFlake].each do |klass|
          expect { described_class.shutdown_on_errors = [klass] }.to raise_error(
            ArgumentError, /shutdown_on_errors doesn't accept #{klass}.*:gateway_error.*canceled.*NOT_FOUND/
          )
        end
      end
    end

    it "still accepts an ancestor of Busybee::GRPC::Error" do
      described_class.shutdown_on_errors = [Busybee::Error]

      expect(described_class.shutdown_on_errors).to eq([Busybee::Error])
    end
  end

  describe ".credentials" do
    it "can be set and retrieved with valid credentials object" do
      creds = Busybee::Credentials.new
      described_class.credentials = creds
      expect(described_class.credentials).to be(creds)
    end

    it "can be set to nil" do
      described_class.credentials = nil
      expect(described_class.credentials).to be_nil
    end

    it "raises ArgumentError when set to non-Credentials object" do
      expect { described_class.credentials = "invalid" }.to raise_error(
        ArgumentError,
        /credentials must be a Busybee::Credentials object, got String/
      )
    end
  end

  describe ".log_format" do
    around do |example|
      original_format = described_class.instance_variable_get(:@log_format)
      original_logger = described_class.logger
      example.run
      described_class.instance_variable_set(:@log_format, original_format)
      described_class.logger = original_logger
    end

    it "defaults to :text" do
      described_class.instance_variable_set(:@log_format, nil)
      expect(described_class.log_format).to be(:text)
    end

    it "accepts valid format as string and returns symbol" do
      described_class.log_format = "json"
      expect(described_class.log_format).to be(:json)
    end

    it "accepts valid format as symbol and returns symbol" do
      described_class.log_format = :json
      expect(described_class.log_format).to be(:json)
    end

    it "rejects invalid format and returns default when no previous value set" do
      described_class.instance_variable_set(:@log_format, nil)
      described_class.log_format = "invalid"
      expect(described_class.log_format).to be(:text)
    end

    it "does not clobber previous valid value when invalid value is set" do
      described_class.log_format = "json"
      described_class.log_format = "invalid"
      expect(described_class.log_format).to be(:json)
    end

    it "logs warning when invalid format is set" do
      logger = instance_double(Logger)
      described_class.logger = logger
      expect(Busybee::Logging).to receive(:warn).with(/Invalid log_format.*invalid.*Valid formats: text, json/) # rubocop:disable RSpec/MessageSpies
      described_class.log_format = "invalid"
    end

    it "allows setting to nil explicitly" do
      described_class.log_format = "json"
      described_class.log_format = nil
      expect(described_class.log_format).to be(:text)
    end
  end

  describe ".credential_type" do
    around do |example|
      original_type = described_class.instance_variable_get(:@credential_type)
      original_logger = described_class.logger
      example.run
      described_class.instance_variable_set(:@credential_type, original_type)
      described_class.logger = original_logger
    end

    it "accepts valid type as string and returns symbol" do
      described_class.credential_type = "insecure"
      expect(described_class.credential_type).to be(:insecure)
    end

    it "accepts valid type as symbol and returns symbol" do
      described_class.credential_type = :insecure
      expect(described_class.credential_type).to be(:insecure)
    end

    it "rejects invalid type and returns nil when no previous value set" do
      described_class.instance_variable_set(:@credential_type, nil)
      described_class.credential_type = "invalid"
      expect(described_class.credential_type).to be_nil
    end

    it "does not clobber previous valid value when invalid value is set" do
      described_class.credential_type = "insecure"
      described_class.credential_type = "invalid"
      expect(described_class.credential_type).to be(:insecure)
    end

    it "logs warning when invalid type is set" do
      logger = instance_double(Logger)
      described_class.logger = logger
      expect(logger).to receive(:warn).with(/Invalid credential_type.*invalid.*Valid types: insecure/) # rubocop:disable RSpec/MessageSpies
      described_class.credential_type = "invalid"
    end

    it "does not log warning when logger is nil" do
      described_class.logger = nil
      expect { described_class.credential_type = "invalid" }.not_to raise_error
    end

    it "falls back to BUSYBEE_CREDENTIAL_TYPE env var" do
      described_class.instance_variable_set(:@credential_type, nil)
      allow(ENV).to receive(:fetch).with("BUSYBEE_CREDENTIAL_TYPE", nil).and_return("insecure")
      expect(described_class.credential_type).to be(:insecure)
    end

    it "validates env var value" do
      described_class.instance_variable_set(:@credential_type, nil)
      allow(ENV).to receive(:fetch).with("BUSYBEE_CREDENTIAL_TYPE", nil).and_return("invalid")
      expect(described_class.credential_type).to be_nil
    end

    it "returns nil when not configured" do
      described_class.instance_variable_set(:@credential_type, nil)
      allow(ENV).to receive(:fetch).with("BUSYBEE_CREDENTIAL_TYPE", nil).and_return(nil)
      expect(described_class.credential_type).to be_nil
    end

    it "treats an empty BUSYBEE_CREDENTIAL_TYPE as unset, without warning" do
      described_class.instance_variable_set(:@credential_type, nil)
      allow(ENV).to receive(:fetch).with("BUSYBEE_CREDENTIAL_TYPE", nil).and_return("")
      log = StringIO.new
      described_class.logger = Logger.new(log)

      expect(described_class.credential_type).to be_nil
      expect(log.string).to be_empty
    end

    it "allows setting to nil explicitly" do
      described_class.credential_type = "insecure"
      described_class.credential_type = nil
      expect(described_class.credential_type).to be_nil
    end
  end
end
