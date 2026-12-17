# frozen_string_literal: true

require "fileutils"
require "tmpdir"

RSpec.describe Busybee::RuntimeConfig do
  let(:worker_class) do
    Class.new(Busybee::Worker) do
      job_type "test_worker"
      def perform; end
    end
  end

  before { stub_const("TestWorker", worker_class) }

  # Save/restore gem-level config that tests may modify
  around do |example|
    saved = %i[
      @default_worker_mode @default_backpressure_delay @default_buffer_throttle @default_max_poll_backoff
      @shutdown_wait_timeout @log_format @worker_name @cluster_address
    ].to_h { |ivar| [ivar, Busybee.instance_variable_get(ivar)] }
    example.run
  ensure
    saved.each { |ivar, val| Busybee.instance_variable_set(ivar, val) }
  end

  describe "#initialize" do
    it "accepts worker_mode" do
      config = described_class.new(worker_mode: :polling)
      expect(config.worker_mode).to eq(:polling)
    end

    it "defaults worker_mode to nil" do
      config = described_class.new
      expect(config.worker_mode).to be_nil
    end

    it "accepts per-worker fields" do
      config = described_class.new(
        backpressure_delay: 3000,
        max_jobs: 10,
        request_timeout: 30_000,
        buffer_throttle: 500
      )
      expect(config).to have_attributes(
        backpressure_delay: 3000,
        max_jobs: 10,
        request_timeout: 30_000,
        buffer_throttle: 500
      )
    end

    it "accepts process-wide fields" do
      config = described_class.new(
        log_format: :json,
        worker_name: "my-worker",
        cluster_address: "zeebe.example.com:26500",
        shutdown_wait_timeout: 7000
      )
      expect(config).to have_attributes(
        log_format: :json,
        worker_name: "my-worker",
        cluster_address: "zeebe.example.com:26500",
        shutdown_wait_timeout: 7000
      )
    end

    it "defaults all fields to nil" do
      config = described_class.new
      expect(config).to have_attributes(
        worker_mode: nil,
        backpressure_delay: nil,
        max_jobs: nil,
        request_timeout: nil,
        buffer: nil,
        buffer_throttle: nil,
        job_timeout: nil,
        fail_job_backoff: nil,
        shutdown_wait_timeout: nil,
        log_format: nil,
        worker_name: nil,
        cluster_address: nil
      )
    end

    it "accepts per-worker overrides" do
      config = described_class.new(
        worker_mode: :hybrid,
        workers: { "TestWorker" => { worker_mode: :polling, max_jobs: 5 } }
      )
      expect(config.worker_mode).to eq(:hybrid)
    end

    it "validates worker_mode" do
      expect { described_class.new(worker_mode: :invalid) }.
        to raise_error(ArgumentError, /Invalid worker mode.*:invalid/)
    end

    it "validates per-worker worker_mode" do
      expect { described_class.new(workers: { "TestWorker" => { worker_mode: :bogus } }) }.
        to raise_error(ArgumentError, /Invalid worker mode.*:bogus/)
    end

    context "with string inputs (YAML compatibility)" do
      it "coerces string worker_mode to symbol" do
        config = described_class.new(worker_mode: "polling")
        expect(config.worker_mode).to eq(:polling)
      end

      it "rejects invalid string worker_mode" do
        expect { described_class.new(worker_mode: "bogus") }.
          to raise_error(ArgumentError, /Invalid worker mode/)
      end

      it "coerces string log_format to symbol" do
        config = described_class.new(log_format: "json")
        expect(config.log_format).to eq(:json)
      end

      it "rejects invalid string log_format" do
        expect { described_class.new(log_format: "xml") }.
          to raise_error(ArgumentError, 'log_format must be one of :text, :json, got "xml"')
      end

      it "coerces per-worker string worker_mode to symbol" do
        config = described_class.new(
          workers: { "TestWorker" => { worker_mode: "streaming" } }
        )
        resolved = config.resolve_for(worker_class)
        expect(resolved.worker_mode).to eq(:streaming)
      end

      it "still accepts symbol worker_mode" do
        config = described_class.new(worker_mode: :hybrid)
        expect(config.worker_mode).to eq(:hybrid)
      end

      it "still accepts symbol log_format" do
        config = described_class.new(log_format: :json)
        expect(config.log_format).to eq(:json)
      end
    end
  end

  describe "#resolve_for" do
    it "returns a RuntimeConfig" do
      config = described_class.new(worker_mode: :polling)
      resolved = config.resolve_for(worker_class)
      expect(resolved).to be_a(described_class)
    end

    context "with worker_mode precedence" do
      it "uses per-worker override over global override" do
        config = described_class.new(
          worker_mode: :hybrid,
          workers: { "TestWorker" => { worker_mode: :polling } }
        )
        expect(config.resolve_for(worker_class).worker_mode).to eq(:polling)
      end

      it "uses global override when no per-worker override" do
        config = described_class.new(worker_mode: :hybrid)
        expect(config.resolve_for(worker_class).worker_mode).to eq(:hybrid)
      end

      it "falls back to worker DSL when no RuntimeConfig override" do
        worker_class.worker_mode :streaming
        config = described_class.new
        expect(config.resolve_for(worker_class).worker_mode).to eq(:streaming)
      end

      it "falls back to gem default when no other source" do
        Busybee.default_worker_mode = :polling
        config = described_class.new
        expect(config.resolve_for(worker_class).worker_mode).to eq(:polling)
      end

      it "prefers per-worker RuntimeConfig over worker DSL" do
        worker_class.worker_mode :streaming
        config = described_class.new(
          workers: { "TestWorker" => { worker_mode: :polling } }
        )
        expect(config.resolve_for(worker_class).worker_mode).to eq(:polling)
      end

      it "prefers global RuntimeConfig over worker DSL" do
        worker_class.worker_mode :streaming
        config = described_class.new(worker_mode: :hybrid)
        expect(config.resolve_for(worker_class).worker_mode).to eq(:hybrid)
      end
    end

    context "with backpressure_delay precedence (4-level: RC per-worker → RC global → DSL → gem)" do
      it "uses per-worker override" do
        worker_class.backpressure_delay 8000
        config = described_class.new(
          backpressure_delay: 6000,
          workers: { "TestWorker" => { backpressure_delay: 2000 } }
        )
        expect(config.resolve_for(worker_class).backpressure_delay).to eq(2000)
      end

      it "uses global RC override" do
        config = described_class.new(backpressure_delay: 6000)
        expect(config.resolve_for(worker_class).backpressure_delay).to eq(6000)
      end

      it "falls back to worker DSL" do
        worker_class.backpressure_delay 8000
        config = described_class.new
        expect(config.resolve_for(worker_class).backpressure_delay).to eq(8000)
      end

      it "falls back to gem default" do
        config = described_class.new
        expect(config.resolve_for(worker_class).backpressure_delay).to eq(
          Busybee::Defaults::DEFAULT_BACKPRESSURE_DELAY_MS
        )
      end
    end

    context "with max_jobs precedence (4-level: RC per-worker → RC global → DSL → gem)" do
      it "uses per-worker override" do
        config = described_class.new(
          max_jobs: 50,
          workers: { "TestWorker" => { max_jobs: 10 } }
        )
        expect(config.resolve_for(worker_class).max_jobs).to eq(10)
      end

      it "uses global RC override" do
        config = described_class.new(max_jobs: 50)
        expect(config.resolve_for(worker_class).max_jobs).to eq(50)
      end

      it "falls back to worker DSL" do
        worker_class.polling max_jobs: 15
        config = described_class.new
        expect(config.resolve_for(worker_class).max_jobs).to eq(15)
      end

      it "falls back to gem default" do
        config = described_class.new
        expect(config.resolve_for(worker_class).max_jobs).to eq(
          Busybee.default_max_jobs
        )
      end
    end

    context "with max_poll_backoff precedence (4-level: RC per-worker → RC global → DSL → gem)" do
      it "uses per-worker override" do
        worker_class.polling max_poll_backoff: 8_000
        config = described_class.new(
          max_poll_backoff: 6_000,
          workers: { "TestWorker" => { max_poll_backoff: 2_000 } }
        )
        expect(config.resolve_for(worker_class).max_poll_backoff).to eq(2_000)
      end

      it "uses global RC override" do
        config = described_class.new(max_poll_backoff: 6_000)
        expect(config.resolve_for(worker_class).max_poll_backoff).to eq(6_000)
      end

      it "falls back to worker DSL" do
        worker_class.polling max_poll_backoff: 8_000
        expect(described_class.new.resolve_for(worker_class).max_poll_backoff).to eq(8_000)
      end

      it "falls back to gem default" do
        Busybee.default_max_poll_backoff = 30_000
        expect(described_class.new.resolve_for(worker_class).max_poll_backoff).to eq(30_000)
      end
    end

    context "with request_timeout precedence" do
      it "uses per-worker override over global" do
        config = described_class.new(
          request_timeout: 90_000,
          workers: { "TestWorker" => { request_timeout: 15_000 } }
        )
        expect(config.resolve_for(worker_class).request_timeout).to eq(15_000)
      end

      it "falls back to worker DSL" do
        worker_class.polling request_timeout: 45_000
        config = described_class.new
        expect(config.resolve_for(worker_class).request_timeout).to eq(45_000)
      end

      it "falls back to gem default" do
        config = described_class.new
        expect(config.resolve_for(worker_class).request_timeout).to eq(
          Busybee.default_polling_request_timeout
        )
      end
    end

    context "with buffer_throttle precedence" do
      it "uses per-worker override" do
        config = described_class.new(
          buffer_throttle: 200,
          workers: { "TestWorker" => { buffer_throttle: 50 } }
        )
        expect(config.resolve_for(worker_class).buffer_throttle).to eq(50)
      end

      it "falls back to worker DSL" do
        worker_class.streaming buffer_throttle: 100
        config = described_class.new
        expect(config.resolve_for(worker_class).buffer_throttle).to eq(100)
      end

      it "falls back to gem default (false)" do
        config = described_class.new
        expect(config.resolve_for(worker_class).buffer_throttle).to be(false)
      end
    end

    context "with job_timeout precedence (YAML-only, no CLI flag)" do
      it "falls back to worker DSL" do
        worker_class.job_timeout 120_000
        config = described_class.new
        expect(config.resolve_for(worker_class).job_timeout).to eq(120_000)
      end

      it "falls back to gem default" do
        config = described_class.new
        expect(config.resolve_for(worker_class).job_timeout).to eq(
          Busybee::Defaults::DEFAULT_JOB_TIMEOUT_MS
        )
      end

      it "allows per-worker override (for YAML)" do
        worker_class.job_timeout 120_000
        config = described_class.new(
          workers: { "TestWorker" => { job_timeout: 30_000 } }
        )
        expect(config.resolve_for(worker_class).job_timeout).to eq(30_000)
      end
    end

    context "with fail_job_backoff precedence" do
      it "uses per-worker override" do
        worker_class.fail_job_backoff 60_000
        config = described_class.new(
          fail_job_backoff: 30_000,
          workers: { "TestWorker" => { fail_job_backoff: 10_000 } }
        )
        expect(config.resolve_for(worker_class).fail_job_backoff).to eq(10_000)
      end

      it "falls back to worker DSL" do
        worker_class.fail_job_backoff 60_000
        config = described_class.new
        expect(config.resolve_for(worker_class).fail_job_backoff).to eq(60_000)
      end

      it "falls back to gem default" do
        config = described_class.new
        expect(config.resolve_for(worker_class).fail_job_backoff).to eq(
          Busybee.default_fail_job_backoff
        )
      end
    end

    context "with buffer precedence" do
      it "uses per-worker override" do
        config = described_class.new(
          workers: { "TestWorker" => { buffer: false } }
        )
        expect(config.resolve_for(worker_class).buffer).to be(false)
      end

      it "falls back to worker DSL" do
        worker_class.streaming buffer: false
        config = described_class.new
        expect(config.resolve_for(worker_class).buffer).to be(false)
      end

      it "falls back to gem default (true)" do
        config = described_class.new
        expect(config.resolve_for(worker_class).buffer).to be(true)
      end
    end

    context "with first_non_nil semantics" do
      it "treats 0 as an explicit value (not nil)" do
        config = described_class.new(
          backpressure_delay: 0,
          workers: { "TestWorker" => { backpressure_delay: 0 } }
        )
        expect(config.resolve_for(worker_class).backpressure_delay).to eq(0)
      end

      it "treats false as an explicit value for buffer_throttle" do
        worker_class.streaming buffer_throttle: 100
        config = described_class.new(
          workers: { "TestWorker" => { buffer_throttle: false } }
        )
        expect(config.resolve_for(worker_class).buffer_throttle).to be(false)
      end
    end

    context "with process-wide fields" do
      it "leaves them out of the resolved config: Busybee holds them" do
        config = described_class.new(log_format: :json, worker_name: "my-worker",
                                     cluster_address: "zeebe.example.com:26500", shutdown_wait_timeout: 6000)
        expect(config.resolve_for(worker_class)).to have_attributes(
          log_format: nil, worker_name: nil, cluster_address: nil, shutdown_wait_timeout: nil
        )
      end
    end

    it "handles worker with no per-worker override" do
      other_worker = Class.new(Busybee::Worker) do
        job_type "other"
        def perform; end
      end
      stub_const("OtherWorker", other_worker)

      config = described_class.new(
        worker_mode: :hybrid,
        max_jobs: 50,
        workers: { "TestWorker" => { worker_mode: :polling, max_jobs: 10 } }
      )
      resolved = config.resolve_for(other_worker)
      expect(resolved).to have_attributes(worker_mode: :hybrid, max_jobs: 50)
    end
  end

  describe ".parse_yaml" do
    let(:yaml_dir) { Dir.mktmpdir("busybee-runtime-config-yaml") }

    def write_yaml(filename, content)
      path = File.join(yaml_dir, filename)
      File.write(path, content)
      path
    end

    after { FileUtils.rm_rf(yaml_dir) }

    it "parses top-level per-worker keys into kwargs" do
      path = write_yaml("basic.yml", <<~YAML)
        worker_mode: hybrid
        max_jobs: 20
        backpressure_delay: 5000
      YAML
      result = described_class.parse_yaml(path)
      expect(result).to eq(worker_mode: :hybrid, max_jobs: 20, backpressure_delay: 5000)
    end

    context "with ERB in the file" do
      around do |example|
        ENV["BUSYBEE_SPEC_MAX_JOBS"] = "40"
        example.run
      ensure
        ENV.delete("BUSYBEE_SPEC_MAX_JOBS")
      end

      it "renders it before reading the settings" do
        path = write_yaml("erb.yml", <<~YAML)
          max_jobs: <%= ENV.fetch("BUSYBEE_SPEC_MAX_JOBS", 5) %>
          <%- if ENV.key?("BUSYBEE_SPEC_MAX_JOBS") -%>
          job_timeout: <%= ENV.fetch("BUSYBEE_SPEC_JOB_TIMEOUT_MS", 90_000) %>
          <%- end -%>
          workers:
            - TunedWorker:
                fail_job_backoff: <%= 2 * 1000 %>
        YAML

        expect(described_class.parse_yaml(path)).to eq(
          max_jobs: 40, job_timeout: 90_000, workers: { "TunedWorker" => { fail_job_backoff: 2000 } }
        )
      end

      it "still loads only plain YAML from what it renders" do
        path = write_yaml("erb_object.yml", "<%= '--- !ruby/object:Object {}' %>\n")

        expect { described_class.parse_yaml(path) }.to raise_error(Psych::DisallowedClass)
      end

      it "names the file and line in an error the template raises" do
        path = write_yaml("erb_missing.yml", "max_jobs: 5\nmax_poll_backoff: <%= ENV.fetch('BUSYBEE_SPEC_UNSET') %>\n")

        expect { described_class.parse_yaml(path) }.to raise_error(KeyError) do |error|
          expect(error.backtrace_locations.first.to_s).to start_with("#{path}:2")
        end
      end
    end

    it "parses all per-worker keys" do # rubocop:disable RSpec/ExampleLength
      path = write_yaml("all_runner.yml", <<~YAML)
        worker_mode: polling
        backpressure_delay: 3000
        max_jobs: 10
        request_timeout: 30000
        max_poll_backoff: 20000
        buffer: true
        buffer_throttle: 500
        job_timeout: 90000
        fail_job_backoff: 15000
      YAML
      result = described_class.parse_yaml(path)
      expect(result).to include(
        worker_mode: :polling,
        backpressure_delay: 3000,
        max_jobs: 10,
        request_timeout: 30_000,
        max_poll_backoff: 20_000,
        buffer: true,
        buffer_throttle: 500,
        job_timeout: 90_000,
        fail_job_backoff: 15_000
      )
    end

    it "rejects a zero, negative or non-duration max_poll_backoff, top level or per worker" do
      ["max_poll_backoff: 0\n", "max_poll_backoff: false\n",
       "workers:\n  - OrderProcessor:\n      max_poll_backoff: -5\n"].each_with_index do |yaml, i|
        path = write_yaml("poll_backoff_#{i}.yml", yaml)
        expect { described_class.parse_yaml(path) }.to raise_error(ArgumentError, /max_poll_backoff/)
      end
    end

    it "reads numeric Strings as the setters do, top level and per worker" do # rubocop:disable RSpec/ExampleLength
      path = write_yaml("strings.yml", <<~YAML)
        max_jobs: "32"
        backpressure_delay: "2000"
        request_timeout: "30000"
        job_timeout: "90000"
        fail_job_backoff: "1500"
        buffer_throttle: "2"
        workers:
          - TunedWorker:
              max_jobs: "8"
              job_timeout: "120000"
      YAML
      expect(described_class.parse_yaml(path)).to eq(
        max_jobs: 32, backpressure_delay: 2000, request_timeout: 30_000, job_timeout: 90_000,
        fail_job_backoff: 1500, buffer_throttle: 2,
        workers: { "TunedWorker" => { max_jobs: 8, job_timeout: 120_000 } }
      )
    end

    it "reads buffer_throttle's three states as the setter does" do
      path = write_yaml("throttle_true.yml", "buffer_throttle: true\n")
      expect(described_class.parse_yaml(path)).to eq(buffer_throttle: 0)
      path = write_yaml("throttle_false.yml", "buffer_throttle: false\n")
      expect(described_class.parse_yaml(path)).to eq(buffer_throttle: false)
    end

    context "with buffer_throttle beside buffer: false" do
      let(:message) { "buffer_throttle cannot be set when buffer is false: there is no buffer to throttle" }

      it "refuses it at the top level" do
        path = write_yaml("throttle_unbuffered.yml", "buffer: \"false\"\nbuffer_throttle: 5\n")
        expect { described_class.parse_yaml(path) }.to raise_error(ArgumentError, message)
      end

      it "refuses it in a workers: entry, naming the worker" do
        path = write_yaml("throttle_unbuffered_worker.yml",
                          "workers:\n  - TunedWorker:\n      buffer: false\n      buffer_throttle: false\n")
        expect { described_class.parse_yaml(path) }.to raise_error(ArgumentError, "TunedWorker: #{message}")
      end

      it "refuses a worker's own buffer_throttle under a top-level buffer: false, naming the worker" do
        path = write_yaml("throttle_split.yml", "buffer: false\nworkers:\n  - TunedWorker:\n      buffer_throttle: 5\n")
        expect { described_class.parse_yaml(path) }.to raise_error(ArgumentError, "TunedWorker: #{message}")
      end

      it "allows it under a top-level buffer: false for a worker that turns its own buffer on" do
        path = write_yaml("throttle_rebuffered.yml",
                          "buffer: false\nworkers:\n  - TunedWorker:\n      buffer: true\n      buffer_throttle: 5\n")
        expect(described_class.parse_yaml(path)).
          to eq(buffer: false, workers: { "TunedWorker" => { buffer: true, buffer_throttle: 5 } })
      end

      it "allows a top-level buffer_throttle beside one worker's buffer: false" do
        path = write_yaml("throttle_default.yml",
                          "buffer_throttle: 5\nworkers:\n  - TunedWorker:\n      buffer: false\n  - OtherWorker\n")
        expect(described_class.parse_yaml(path)).
          to eq(buffer_throttle: 5, workers: { "TunedWorker" => { buffer: false }, "OtherWorker" => {} })
      end
    end

    it "leaves an empty value unset" do
      path = write_yaml("null.yml", "max_jobs:\njob_timeout:\nbuffer:\n")
      expect(described_class.parse_yaml(path)).to eq(max_jobs: nil, job_timeout: nil, buffer: nil)
    end

    {
      "false" => false, '"false"' => false, "true" => true, '"true"' => true, "0" => true, "wombat" => true,
      '""' => nil, '"  "' => nil
    }.each do |written, read|
      it "reads buffer: #{written} as #{read.inspect}, top level and per worker" do
        path = write_yaml("buffer.yml", "buffer: #{written}\nworkers:\n  - TunedWorker:\n      buffer: #{written}\n")
        expect(described_class.parse_yaml(path)).to eq(buffer: read, workers: { "TunedWorker" => { buffer: read } })
      end
    end

    {
      "max_jobs: lots" => 'max_jobs accepts a positive Integer or numeric String, got "lots" (String)',
      "max_jobs: 0" => "max_jobs must be positive, got 0",
      "max_jobs: 32.0" => "max_jobs accepts a positive Integer or numeric String, got 32.0 (Float)",
      'job_timeout: "30 seconds"' => "job_timeout accepts a number, ActiveSupport::Duration, or numeric String, " \
                                     'got non-numeric String "30 seconds"',
      "backpressure_delay: [2000]" => "backpressure_delay accepts a number, ActiveSupport::Duration, or numeric " \
                                      "String, got Array",
      "buffer_throttle: -5" => "buffer_throttle must be non-negative, got -5",
      "job_timeout: 0" => "job_timeout must be positive, got 0",
      'fail_job_backoff: "-5"' => 'fail_job_backoff must be non-negative, got "-5"'
    }.each do |yaml, message|
      it "refuses #{yaml} with the setter's message" do
        path = write_yaml("refused.yml", "#{yaml}\n")
        expect { described_class.parse_yaml(path) }.to raise_error(ArgumentError, message)
      end

      it "refuses #{yaml} in a workers: entry, naming the worker" do
        path = write_yaml("refused_worker.yml", "workers:\n  - TunedWorker:\n      #{yaml}\n")
        expect { described_class.parse_yaml(path) }.to raise_error(ArgumentError, "TunedWorker: #{message}")
      end
    end

    {
      "top level" => "job_timeout: 30\n",
      "a workers: entry" => "workers:\n  - TunedWorker:\n      job_timeout: 30\n",
      "the top-level shutdown_wait_timeout" => "shutdown_wait_timeout: 30\n"
    }.each do |where, yaml|
      it "warns of a duration at #{where} that reads like seconds written as milliseconds, with YAML's remedy" do
        allow(Busybee::Logging).to receive(:warn)
        described_class.parse_yaml(write_yaml("small.yml", yaml))
        expect(Busybee::Logging).to have_received(:warn).once
        expect(Busybee::Logging).to have_received(:warn).with(/: 30ms seems unusually small.*, write 30000\z/)
      end
    end

    it "parses a top-level shutdown_wait_timeout, reading it as its setter does" do
      path = write_yaml("shutdown_wait.yml", "shutdown_wait_timeout: \"8000\"\n")
      expect(described_class.parse_yaml(path)).to eq(shutdown_wait_timeout: 8000)
    end

    it "rejects shutdown_wait_timeout as a per-worker override" do
      path = write_yaml("per_worker_shutdown_wait.yml", <<~YAML)
        workers:
          - OrderProcessor:
              shutdown_wait_timeout: 8000
      YAML
      expect { described_class.parse_yaml(path) }.to raise_error(ArgumentError, /shutdown_wait_timeout/)
    end

    it "parses workers list into per-worker overrides" do
      path = write_yaml("workers.yml", <<~YAML)
        worker_mode: hybrid
        workers:
          - OrderProcessor:
              worker_mode: polling
              max_jobs: 5
              max_poll_backoff: 30000
          - NotificationSender:
              worker_mode: streaming
      YAML
      result = described_class.parse_yaml(path)
      expect(result[:workers]).to eq(
        "OrderProcessor" => { worker_mode: :polling, max_jobs: 5, max_poll_backoff: 30_000 },
        "NotificationSender" => { worker_mode: :streaming }
      )
    end

    it "returns kwargs usable by RuntimeConfig.new" do
      path = write_yaml("usable.yml", <<~YAML)
        worker_mode: polling
        max_jobs: 10
        workers:
          - TestWorker:
              worker_mode: streaming
      YAML
      result = described_class.parse_yaml(path)
      config = described_class.new(**result)
      expect(config.worker_mode).to eq(:polling)
      expect(config.max_jobs).to eq(10)
    end

    it "parses bare string workers with no overrides" do
      path = write_yaml("bare_workers.yml", <<~YAML)
        workers:
          - SimpleWorker
          - AnotherWorker
      YAML
      result = described_class.parse_yaml(path)
      expect(result[:workers]).to eq(
        "SimpleWorker" => {},
        "AnotherWorker" => {}
      )
    end

    it "parses mixed list of bare strings and workers with overrides" do
      path = write_yaml("mixed.yml", <<~YAML)
        max_jobs: 10
        workers:
          - SimpleWorker
          - TunedWorker:
              max_jobs: 32
          - AnotherSimpleWorker
      YAML
      result = described_class.parse_yaml(path)
      expect(result[:workers]).to eq(
        "SimpleWorker" => {},
        "TunedWorker" => { max_jobs: 32 },
        "AnotherSimpleWorker" => {}
      )
    end

    it "handles flat override syntax (overrides as sibling keys)" do
      path = write_yaml("flat.yml", <<~YAML)
        workers:
          - OrderProcessor:
            worker_mode: polling
            max_jobs: 5
      YAML
      result = described_class.parse_yaml(path)
      expect(result[:workers]).to eq(
        "OrderProcessor" => { worker_mode: :polling, max_jobs: 5 }
      )
    end

    it "returns empty hash for YAML with no keys" do
      path = write_yaml("empty.yml", "")
      result = described_class.parse_yaml(path)
      expect(result).to eq({})
    end

    it "symbolizes top-level keys" do
      path = write_yaml("string_keys.yml", <<~YAML)
        worker_mode: hybrid
      YAML
      result = described_class.parse_yaml(path)
      expect(result.keys).to all(be_a(Symbol))
    end

    it "symbolizes per-worker override keys but keeps worker names as strings" do
      path = write_yaml("worker_keys.yml", <<~YAML)
        workers:
          - MyWorker:
              max_jobs: 10
      YAML
      result = described_class.parse_yaml(path)
      expect(result[:workers].keys).to eq(["MyWorker"])
      expect(result[:workers]["MyWorker"].keys).to all(be_a(Symbol))
    end

    context "with YAML of the wrong shape" do
      {
        "hello\n" => "YAML config must be a mapping of settings, got String",
        "- polling\n" => "YAML config must be a mapping of settings, got Array",
        "1: x\n" => "Unrecognized YAML key: 1. Valid keys: #{described_class::VALID_YAML_KEYS.join(', ')}",
        "workers: 5\n" => "workers must be a list of worker class names, got Integer",
        "workers: [5]\n" => "Each workers entry must be a worker class name or a mapping, got 5 (Integer)",
        "workers:\n  - MyWorker:\n      1: x\n" => "Unrecognized override keys for MyWorker: 1. " \
                                                   "Valid keys: #{described_class::WORKER_SCOPED_KEYS.join(', ')}"
      }.each do |yaml, message|
        it "refuses #{yaml.inspect} with ArgumentError" do
          path = write_yaml("shape.yml", yaml)
          expect { described_class.parse_yaml(path) }.to raise_error(ArgumentError, message)
        end
      end
    end

    context "with invalid YAML content" do
      it "rejects unrecognized top-level keys" do
        path = write_yaml("bad_key.yml", <<~YAML)
          worker_mode: polling
          typo_key: 42
        YAML
        expect { described_class.parse_yaml(path) }.to raise_error(
          ArgumentError, /unrecognized.*typo_key/i
        )
      end

      it "lists valid keys in the error for unrecognized top-level keys" do
        path = write_yaml("bad_key2.yml", <<~YAML)
          nope: true
        YAML
        expect { described_class.parse_yaml(path) }.to raise_error(
          ArgumentError, /worker_mode.*workers/
        )
      end

      it "rejects process-wide fields in YAML (log_format)" do
        path = write_yaml("log_format.yml", <<~YAML)
          worker_mode: polling
          log_format: json
        YAML
        expect { described_class.parse_yaml(path) }.to raise_error(
          ArgumentError, /log_format.*CLI-only/i
        )
      end

      it "rejects process-wide fields in YAML (worker_name)" do
        path = write_yaml("worker_name.yml", <<~YAML)
          worker_name: my-worker
        YAML
        expect { described_class.parse_yaml(path) }.to raise_error(
          ArgumentError, /worker_name.*CLI-only/i
        )
      end

      it "rejects process-wide fields in YAML (cluster_address)" do
        path = write_yaml("cluster.yml", <<~YAML)
          cluster_address: zeebe:26500
        YAML
        expect { described_class.parse_yaml(path) }.to raise_error(
          ArgumentError, /cluster_address.*CLI-only/i
        )
      end

      it "rejects unrecognized per-worker override keys" do
        path = write_yaml("bad_worker_key.yml", <<~YAML)
          workers:
            - MyWorker:
                worker_mode: polling
                bogus_setting: true
        YAML
        expect { described_class.parse_yaml(path) }.to raise_error(
          ArgumentError, /unrecognized.*MyWorker.*bogus_setting/i
        )
      end
    end
  end

  describe "#polling_options" do
    it "returns max_jobs, request_timeout, and job_timeout" do
      config = described_class.new(max_jobs: 10, request_timeout: 30_000, job_timeout: 90_000)
      expect(config.polling_options).to eq(max_jobs: 10, request_timeout: 30_000, job_timeout: 90_000)
    end

    it "returns nil values when not set" do
      config = described_class.new
      expect(config.polling_options).to eq(max_jobs: nil, request_timeout: nil, job_timeout: nil)
    end

    it "returns populated values after resolve_for" do
      config = described_class.new
      resolved = config.resolve_for(worker_class)
      expect(resolved.polling_options).to eq(
        max_jobs: Busybee.default_max_jobs,
        request_timeout: Busybee.default_polling_request_timeout,
        job_timeout: Busybee.default_job_timeout
      )
    end
  end
end
