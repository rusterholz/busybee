# frozen_string_literal: true

require "active_support/core_ext/numeric/time"
require "concurrent"
require "fileutils"
require "json"
require "logger"
require "stringio"
require "tmpdir"

RSpec.describe Busybee::CLI do
  let(:worker_class) do
    Class.new(Busybee::Worker) do
      job_type "test_cli_worker"
      def perform; end
    end
  end

  let(:second_worker_class) do
    Class.new(Busybee::Worker) do
      job_type "second_worker"
      def perform; end
    end
  end

  before do
    stub_const("TestCLIWorker", worker_class)
    Busybee.logger = nil # keeps the CLI's own logger off the suite's stdout, except where it's the subject
  end

  # Runs the block where config/environment.rb would load, in its place.
  def while_loading_rails(&block)
    allow(Busybee::CLI::LoadEnvironment).to receive(:require) do |path|
      block.call if path == Busybee::CLI::LoadEnvironment::RAILS_ENVIRONMENT
    end
  end

  # Save/restore gem-level config that apply_global_config! may modify
  around do |example|
    ivars = Busybee::RuntimeConfig::PROCESS_WIDE_SETTINGS.map { |field| :"@#{field}" } << :@cli_sources
    saved = ivars.to_h { |ivar| [ivar, Busybee.instance_variable_get(ivar)] }
    saved.each_key { |ivar| Busybee.instance_variable_set(ivar, nil) } # a flag fills only an unset slot
    example.run
  ensure
    saved.each { |ivar, val| Busybee.instance_variable_set(ivar, val) }
  end

  describe "#initialize" do
    context "with option parsing" do
      it "prints version and exits for --version" do
        expect do
          described_class.new(["--version"])
        end.to output(/#{Regexp.escape(Busybee::VERSION)}/).to_stdout.and raise_error(SystemExit)
      end

      it "prints version and exits for -v" do
        expect do
          described_class.new(["-v"])
        end.to output(/#{Regexp.escape(Busybee::VERSION)}/).to_stdout.and raise_error(SystemExit)
      end

      it "prints usage and exits for --help" do
        expect do
          described_class.new(["--help"])
        end.to output(/Usage:/).to_stdout.and raise_error(SystemExit)
      end

      it "lists the worker modes and log formats Configure accepts in --help" do
        stub_const("Busybee::Configure::VALID_WORKER_MODES", %i[polling streaming hybrid batch])
        stub_const("Busybee::Configure::VALID_LOG_FORMATS", %i[text json logfmt])
        expect do
          described_class.new(["--help"])
        end.to output(/Worker mode \(polling, streaming, hybrid, batch\).*Log format \(text, json, logfmt\)/m).
          to_stdout.and raise_error(SystemExit)
      end

      it "parses --worker-mode into runtime config" do
        cli = described_class.new(["--worker-mode", "polling", "TestCLIWorker"])
        expect(cli.runtime_config.worker_mode).to eq(:polling)
      end

      it "defaults runtime config worker_mode to nil when not specified" do
        cli = described_class.new(["TestCLIWorker"])
        expect(cli.runtime_config.worker_mode).to be_nil
      end

      it "accepts the short form -m for worker mode" do
        cli = described_class.new(["-m", "streaming", "TestCLIWorker"])
        expect(cli.runtime_config.worker_mode).to eq(:streaming)
      end

      it "raises on invalid worker mode" do
        expect do
          described_class.new(["--worker-mode", "bogus", "TestCLIWorker"])
        end.to raise_error(ArgumentError, /Invalid worker mode/)
      end

      it "parses --log-format and its short form -l" do
        cli = described_class.new(["-l", "json", "TestCLIWorker"])
        expect(cli.runtime_config.log_format).to eq(:json)
      end

      it "parses --worker-name and its short form -n" do
        cli = described_class.new(["-n", "my-worker", "TestCLIWorker"])
        expect(cli.runtime_config.worker_name).to eq("my-worker")
      end

      it "parses --cluster-address and its short form -a" do
        cli = described_class.new(["-a", "zeebe.example.com:26500", "TestCLIWorker"])
        expect(cli.runtime_config.cluster_address).to eq("zeebe.example.com:26500")
      end

      it "has no flag for shutdown_wait_timeout" do
        expect do
          described_class.new(["--shutdown-wait-timeout", "8000", "TestCLIWorker"])
        end.to raise_error(OptionParser::InvalidOption, /--shutdown-wait-timeout/)
      end

      it "collects remaining positional args as worker class names" do
        cli = described_class.new(["TestCLIWorker"])
        expect(cli.worker_class_names).to eq(["TestCLIWorker"])
      end

      it "collects multiple worker class names" do
        stub_const("SecondCLIWorker", second_worker_class)
        cli = described_class.new(%w[TestCLIWorker SecondCLIWorker])
        expect(cli.worker_class_names).to eq(%w[TestCLIWorker SecondCLIWorker])
      end

      it "raises on unrecognized flags" do
        expect do
          described_class.new(["--bogus-flag", "TestCLIWorker"])
        end.to raise_error(OptionParser::InvalidOption)
      end
    end

    context "with --config flag" do
      let(:yaml_dir) { Dir.mktmpdir("busybee-cli-yaml") }

      after { FileUtils.rm_rf(yaml_dir) }

      def write_yaml(filename, content)
        path = File.join(yaml_dir, filename)
        File.write(path, content)
        path
      end

      it "stores config_file path from -c" do
        cli = described_class.allocate
        cli.send(:instance_variable_set, :@worker_class_names, [])
        cli.send(:instance_variable_set, :@parsed_options, {})
        cli.send(:parse_options!, ["-c", "config/busybee.yml"])
        expect(cli.instance_variable_get(:@parsed_options)[:config_file]).to eq("config/busybee.yml")
      end

      it "raises when --config and --worker-mode are both provided" do
        expect do
          described_class.new(["--config", "config/busybee.yml", "--worker-mode", "polling"])
        end.to raise_error(ArgumentError, /--config.*--worker-mode.*mutually exclusive/i)
      end

      it "raises when --config and positional worker args are both provided" do
        expect do
          described_class.new(["--config", "config/busybee.yml", "TestCLIWorker"])
        end.to raise_error(ArgumentError, /--config.*positional.*mutually exclusive/i)
      end

      it "allows process-wide flags alongside --config without mutual exclusion error" do
        yaml_path = write_yaml("process_wide.yml", <<~YAML)
          worker_mode: polling
          workers:
            - TestCLIWorker
        YAML
        expect do
          described_class.new(["-c", yaml_path, "-l", "json", "-n", "my-worker"])
        end.not_to raise_error
      end

      it "loads worker classes from YAML workers keys" do
        path = write_yaml("workers.yml", <<~YAML)
          workers:
            - TestCLIWorker
        YAML
        cli = described_class.new(["-c", path])
        expect(cli.worker_classes).to eq([TestCLIWorker])
      end

      it "loads multiple worker classes from YAML" do
        stub_const("SecondCLIWorker", second_worker_class)
        path = write_yaml("multi.yml", <<~YAML)
          workers:
            - TestCLIWorker:
                worker_mode: polling
            - SecondCLIWorker:
                worker_mode: streaming
        YAML
        cli = described_class.new(["-c", path])
        expect(cli.worker_classes).to contain_exactly(TestCLIWorker, SecondCLIWorker)
      end

      it "builds RuntimeConfig from YAML per-worker fields" do
        path = write_yaml("runner.yml", <<~YAML)
          worker_mode: hybrid
          max_jobs: 20
          workers:
            - TestCLIWorker
        YAML
        cli = described_class.new(["-c", path])
        expect(cli.runtime_config).to have_attributes(worker_mode: :hybrid, max_jobs: 20)
      end

      it "includes per-worker overrides from YAML in RuntimeConfig" do
        path = write_yaml("per_worker.yml", <<~YAML)
          worker_mode: hybrid
          workers:
            - TestCLIWorker:
                worker_mode: polling
                max_jobs: 5
        YAML
        cli = described_class.new(["-c", path])
        resolved = cli.runtime_config.resolve_for(worker_class)
        expect(resolved).to have_attributes(worker_mode: :polling, max_jobs: 5)
      end

      it "merges CLI process-wide flags into YAML config, keeping YAML's shutdown_wait_timeout" do
        path = write_yaml("merge.yml", <<~YAML)
          worker_mode: polling
          shutdown_wait_timeout: 8000
          workers:
            - TestCLIWorker
        YAML
        cli = described_class.new(["-c", path, "-l", "json", "-n", "my-worker", "-a", "zeebe:26500"])
        expect(cli.runtime_config).to have_attributes(
          log_format: :json,
          worker_name: "my-worker",
          cluster_address: "zeebe:26500",
          shutdown_wait_timeout: 8000
        )
      end

      it "takes shutdown_wait_timeout from the top of the YAML into gem config" do
        path = write_yaml("shutdown_wait.yml", <<~YAML)
          shutdown_wait_timeout: 8000
          workers:
            - TestCLIWorker
        YAML
        cli = described_class.new(["-c", path])
        expect([cli.runtime_config.shutdown_wait_timeout, Busybee.shutdown_wait_timeout]).to eq([8000, 8000])
      end

      it "applies process-wide flags to gem config" do
        path = write_yaml("apply.yml", <<~YAML)
          workers:
            - TestCLIWorker
        YAML
        described_class.new(["-c", path, "-l", "json"])
        expect(Busybee.log_format).to eq(:json)
      end

      it "raises when YAML specifies an unknown worker class" do
        path = write_yaml("bad_worker.yml", <<~YAML)
          workers:
            - NonexistentWorker
        YAML
        expect do
          described_class.new(["-c", path])
        end.to raise_error(Busybee::WorkerNotFound, /NonexistentWorker/)
      end

      it "raises when YAML has no workers key" do
        path = write_yaml("no_workers.yml", <<~YAML)
          worker_mode: polling
        YAML
        expect do
          described_class.new(["-c", path])
        end.to raise_error(Busybee::NoWorkersSpecified)
      end
    end

    context "with Rails environment loading" do
      it "requires the Railtie then config/environment when Rails is available" do
        loaded_paths = []
        allow(Busybee::CLI::LoadEnvironment).to receive(:require) do |path|
          loaded_paths << path
          true
        end

        described_class.new(["TestCLIWorker"])
        # The backstop Railtie require lands after Rails and before config/environment's initialize!.
        expect(loaded_paths).to eq(["rails", "busybee/railtie", "./config/environment"])
      end

      it "skips Rails loading when BUSYBEE_SKIP_RAILS is set" do
        allow(Busybee::CLI::LoadEnvironment).to receive(:require) do |_path|
          raise "should not be called"
        end

        begin
          ENV["BUSYBEE_SKIP_RAILS"] = "1"
          expect { described_class.new(["TestCLIWorker"]) }.not_to raise_error
        ensure
          ENV.delete("BUSYBEE_SKIP_RAILS")
        end
      end

      it "loads Rails when BUSYBEE_SKIP_RAILS is empty" do
        loaded_paths = []
        allow(Busybee::CLI::LoadEnvironment).to receive(:require) do |path|
          loaded_paths << path
          true
        end

        begin
          ENV["BUSYBEE_SKIP_RAILS"] = ""
          described_class.new(["TestCLIWorker"])
        ensure
          ENV.delete("BUSYBEE_SKIP_RAILS")
        end
        expect(loaded_paths).to eq(["rails", "busybee/railtie", "./config/environment"])
      end

      it "logs a failure to load config/environment, then raises it" do
        boot_failure = StandardError.new("boot failed")
        allow(Busybee::CLI::LoadEnvironment).to receive(:require) do |path|
          raise boot_failure if path == "./config/environment"
        end

        lines = capture_busybee_log { expect { described_class.new(["TestCLIWorker"]) }.to raise_error(boot_failure) }

        expect(lines).to eq(["ERROR [busybee] Failed to load Rails environment in #{Dir.pwd}; " \
                             "set BUSYBEE_SKIP_RAILS=1 if this is not a Rails app (StandardError: boot failed)"])
      end
    end

    context "with worker class loading" do
      it "resolves worker class names to constants" do
        cli = described_class.new(["TestCLIWorker"])
        expect(cli.worker_classes).to eq([TestCLIWorker])
      end

      it "resolves multiple worker classes" do
        stub_const("SecondCLIWorker", second_worker_class)
        cli = described_class.new(%w[TestCLIWorker SecondCLIWorker])
        expect(cli.worker_classes).to eq([TestCLIWorker, SecondCLIWorker])
      end

      it "raises when no worker classes are specified" do
        expect do
          described_class.new([])
        end.to raise_error(Busybee::NoWorkersSpecified)
      end

      it "raises when a worker class name cannot be resolved" do
        expect do
          described_class.new(["NonexistentWorker"])
        end.to raise_error(Busybee::WorkerNotFound, /NonexistentWorker/)
      end
    end

    context "with process-wide config application" do
      it "applies log_format to gem config" do
        described_class.new(["-l", "json", "TestCLIWorker"])
        expect(Busybee.log_format).to eq(:json)
      end

      it "applies worker_name to gem config" do
        described_class.new(["-n", "my-worker", "TestCLIWorker"])
        expect(Busybee.worker_name).to eq("my-worker")
      end

      it "applies cluster_address to gem config" do
        described_class.new(["-a", "zeebe.example.com:26500", "TestCLIWorker"])
        expect(Busybee.cluster_address).to eq("zeebe.example.com:26500")
      end

      it "connects to the --cluster-address given over CLUSTER_ADDRESS" do
        stub_credential_env_vars
        allow(ENV).to receive(:fetch).with("CLUSTER_ADDRESS", nil).and_return("env:26500")

        cli = described_class.new(["-a", "zeebe.example.com:26500", "TestCLIWorker"])
        expect(cli.send(:client).cluster_address).to eq("zeebe.example.com:26500")
      end

      it "applies them before loading Rails, so the app's configuration has the last word" do
        seen = nil
        while_loading_rails do
          seen = [Busybee.log_format, Busybee.worker_name, Busybee.cluster_address]
          Busybee.worker_name = "app-worker"
        end
        described_class.new(["-l", "json", "-n", "flag-worker", "-a", "flag:26500", "TestCLIWorker"])

        expect(seen).to eq([:json, "flag-worker", "flag:26500"])
        expect(Busybee.worker_name).to eq("app-worker")
      end

      it "keeps a value the app configured ahead of it, saying so" do
        Busybee.worker_name = "app-worker"
        lines = capture_busybee_log { described_class.new(["-n", "flag-worker", "TestCLIWorker"]) }

        expect(Busybee.worker_name).to eq("app-worker")
        expect(lines.grep(/Overriding/)).to eq(['INFO [busybee] Overriding --worker-name "flag-worker" with ' \
                                                'Busybee.worker_name "app-worker"'])
      end

      it "gives way silently to the same value configured ahead of it" do
        Busybee.worker_name = "same-worker"
        lines = capture_busybee_log { described_class.new(["-n", "same-worker", "TestCLIWorker"]) }

        expect(lines.grep(/Overriding/)).to be_empty
      end
    end

    context "with shutdown_wait_timeout spelled as a String in YAML" do
      let(:yaml_dir) { Dir.mktmpdir("busybee-cli-yaml") }

      after { FileUtils.rm_rf(yaml_dir) }

      def config_with(value)
        File.join(yaml_dir, "config.yml").tap do |path|
          File.write(path, "shutdown_wait_timeout: \"#{value}\"\nworkers:\n  - TestCLIWorker\n")
        end
      end

      it "converts it to milliseconds for every worker in the process" do
        described_class.new(["-c", config_with(8000)])
        expect(Busybee.shutdown_wait_timeout).to eq(8000)
      end

      it "warns once on one under a second, with YAML's remedy" do
        lines = capture_busybee_log { described_class.new(["-c", config_with(500)]) }

        expect(lines.grep(/seems unusually small/)).to eq(
          ["WARN [busybee] shutdown_wait_timeout: 500ms seems unusually small for this setting. Durations here " \
           "are milliseconds; if you meant 500 seconds, write 500000"]
        )
      end

      it "applies it before loading Rails, so the app's configuration has the last word" do
        seen = nil
        while_loading_rails do
          seen = Busybee.shutdown_wait_timeout
          Busybee.shutdown_wait_timeout = 3000
        end
        described_class.new(["-c", config_with(8000)])

        expect(seen).to eq(8000)
        expect(Busybee.shutdown_wait_timeout).to eq(3000)
      end

      it "keeps a value the app configured ahead of it, naming YAML as what gave way" do
        Busybee.shutdown_wait_timeout = 3000
        lines = capture_busybee_log { described_class.new(["-c", config_with(8000)]) }

        expect(Busybee.shutdown_wait_timeout).to eq(3000)
        expect(lines.grep(/Overriding/)).to eq(["INFO [busybee] Overriding YAML shutdown_wait_timeout 8000 with " \
                                                "Busybee.shutdown_wait_timeout 3000"])
      end

      it "gives way silently to the same duration the app configured in another unit" do
        Busybee.shutdown_wait_timeout = 8.seconds
        lines = capture_busybee_log { described_class.new(["-c", config_with(8000)]) }

        expect(lines.grep(/Overriding/)).to be_empty
      end

      it "does not override gem config when flags are not provided" do
        original_format = Busybee.log_format
        described_class.new(["TestCLIWorker"])
        expect(Busybee.log_format).to eq(original_format)
      end
    end

    context "with the CLI's own logger" do
      before { Busybee.instance_variable_set(:@logger_configured, nil) }

      it "logs to stdout at info when no logger is configured" do
        Busybee.instance_variable_set(:@logger, nil)
        ENV["BUSYBEE_SKIP_RAILS"] = "1" # so a Rails row's bundle logs nothing about Rails

        expect do
          described_class.new(["TestCLIWorker"])
          Busybee::Logging.debug("not at info")
          Busybee::Logging.info("at info")
        end.to output(/\AI, \[[^\]]+\]  INFO -- : \[busybee\] at info\n\z/).to_stdout
      ensure
        ENV.delete("BUSYBEE_SKIP_RAILS")
      end

      it "keeps a logger configured before it" do
        configured = Logger.new(StringIO.new)
        Busybee.logger = configured
        described_class.new(["TestCLIWorker"])

        expect(Busybee.logger).to be(configured)
      end

      it "keeps logging off when nil was configured before it" do
        Busybee.logger = nil
        expect { described_class.new(["TestCLIWorker"]) }.not_to output.to_stdout

        expect(Busybee.logger).to be_nil
      end

      it "writes in the --log-format given, from the first line it logs while loading Rails" do
        allow(Busybee::CLI::LoadEnvironment).to receive(:require) do |path|
          Busybee::Logging.info("booting") if path == "./config/environment"
        end
        lines = capture_busybee_log do
          Busybee.instance_variable_set(:@log_format, nil)
          described_class.new(["-l", "json", "TestCLIWorker"])
        end

        expect(JSON.parse(lines.first.delete_prefix("INFO "))).to include("message" => "[busybee] booting")
      end

      it "keeps a format configured while Rails loads, in place of the --log-format given" do
        while_loading_rails { Busybee.log_format = :text }
        format = nil
        lines = capture_busybee_log do
          Busybee.instance_variable_set(:@log_format, nil)
          described_class.new(["-l", "json", "TestCLIWorker"])
          format = Busybee.log_format # the capture restores its own format on the way out
        end

        expect(format).to eq(:text)
        expect(lines.grep(/Overriding/)).to be_empty
      end
    end
  end

  # A trap can land while the main thread is inside a log write, which holds off
  # interrupts; the signal's thread must not inherit that, or a hook hung on it
  # outlives the process's own exit.
  describe "a signal's thread" do
    let(:cli) { described_class.new(["TestCLIWorker"]) }
    let(:release) { Concurrent::Event.new }
    let(:traps) { {} }

    after { release.set }

    it "can be ended at exit, even when its trap interrupted a log write" do
      held = release
      stopping = Concurrent::Event.new
      runner = instance_double(Busybee::Runner::Polling)
      allow(runner).to receive(:stop!) { stopping.set && held.wait(10) } # past the join below
      allow(cli).to receive(:trap) { |signal, &handler| traps[signal] = handler }
      cli.instance_variable_set(:@runner, runner)
      cli.send(:setup_signal_handlers!)
      Thread.handle_interrupt(Object => :never) { traps.fetch("TERM").call }
      thread = cli.instance_variable_get(:@signal_threads).first
      stopping.wait(5)
      thread.kill

      expect(thread.join(3)).to eq(thread)
    end
  end

  describe "#handle_signal" do
    let(:runner) { instance_double(Busybee::Runner::Polling, stopping?: false, stop!: nil, kill!: nil) }
    let(:cli) { described_class.new(["TestCLIWorker"]) }

    before do
      cli.instance_variable_set(:@runner, runner)
    end

    it "calls stop! on first signal" do
      cli.send(:handle_signal, "TERM")
      expect(runner).to have_received(:stop!)
    end

    it "maps TERM → stop!(reason: :sigterm)" do
      cli.send(:handle_signal, "TERM")
      expect(runner).to have_received(:stop!).with(reason: :sigterm)
    end

    it "maps INT → stop!(reason: :sigint)" do
      cli.send(:handle_signal, "INT")
      expect(runner).to have_received(:stop!).with(reason: :sigint)
    end

    it "maps QUIT → stop!(reason: :sigquit)" do
      cli.send(:handle_signal, "QUIT")
      expect(runner).to have_received(:stop!).with(reason: :sigquit)
    end

    it "does not call kill! on first signal" do
      cli.send(:handle_signal, "TERM")
      expect(runner).not_to have_received(:kill!)
    end

    it "calls kill! and exit! on second signal" do
      allow(cli).to receive(:exit!)

      cli.send(:handle_signal, "TERM")
      cli.send(:handle_signal, "TERM")

      expect(runner).to have_received(:stop!).once
      expect(runner).to have_received(:kill!).once
      expect(cli).to have_received(:exit!).with(1)
    end

    # A real multi-worker runner whose on_worker_stop_requested hangs: the first
    # signal's stop is stuck inside it for the first worker when the second signal
    # arrives, and the kill's own stop reaches the second worker's.
    context "when the second signal arrives while the first's stop is still under way", :gateway do
      let(:release) { Concurrent::Event.new }
      let(:announcing) { Concurrent::Event.new }
      let(:started) { Concurrent::CountDownLatch.new(2) }
      let(:runner) do
        workers = %w[FirstSignalledWorker SecondSignalledWorker].map do |name|
          stub_const(name, Class.new(Busybee::Worker) do
            job_type name
            worker_mode :polling
          end)
        end
        Busybee::Runner::Multi.new(workers, client: gateway.client)
      end

      let(:run_thread) { Thread.new { runner.run! rescue nil } } # rubocop:disable Style/RescueModifier

      around { |example| isolate_busybee_hooks { example.run } }

      before do
        gateway.on(:activate_jobs) do
          sleep 0.02
          [Busybee::GRPC::ActivateJobsResponse.new(jobs: [])]
        end
        busy = announcing
        held = release
        latch = started
        Busybee.on_worker_started { |_status| latch.count_down }
        Busybee.on_worker_stop_requested do |_status|
          busy.set
          held.wait(3)
        end
        stub_const("Busybee::CLI::Stopping::FORCED_EXIT_WAIT_SECONDS", 0.2)
        allow(cli).to receive(:exit!)
        run_thread
        started.wait(5)
      end

      after do
        release.set
        run_thread.join(5)
      end

      def elapsed
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        yield
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      end

      it "forces the shutdown within its fixed wait, however long the hooks hang" do
        first = Thread.new { cli.send(:handle_signal, "TERM") }
        expect(announcing.wait(2)).to be(true)
        took = elapsed { cli.send(:handle_signal, "TERM") }
        release.set
        first.join(3)

        aggregate_failures do
          expect(took).to be < 1.5 # well short of the 3s hang
          expect(cli).to have_received(:exit!).with(1)
          expect(Busybee::Runner.exit_immediately?).to be(true)
        end
      end
    end

    # A real worker no signal has stopped yet, so the kill's own stop announces,
    # and its on_worker_stop_requested fails unrecoverably.
    context "when the kill's stop announcement fails unrecoverably" do
      let(:runner) do
        resolved = Busybee::RuntimeConfig.new.resolve_for(TestCLIWorker)
        Busybee::Runner::Polling.new(TestCLIWorker, runtime_config: resolved, client: instance_double(Busybee::Client))
      end

      around do |example|
        reporting = Thread.report_on_exception
        Thread.report_on_exception = false
        isolate_busybee_hooks { example.run }
      ensure
        Thread.report_on_exception = reporting
      end

      before do
        Busybee.on_worker_stop_requested { |_status| raise NoMemoryError, "failed to allocate memory" }
        allow(cli).to receive(:exit!).and_raise(SystemExit) # exit! never returns
      end

      it "still exits" do
        expect { cli.send(:force_exit) }.to raise_error(SystemExit)
        expect(cli).to have_received(:exit!).with(1)
      end
    end
  end

  describe "#run" do
    context "with signal handling setup" do
      let(:cli) { described_class.new(["TestCLIWorker"]) }

      it "traps INT, QUIT, and TERM signals" do
        trapped_signals = []
        allow(cli).to receive(:trap) { |sig, &_block| trapped_signals << sig }

        runner = instance_double(Busybee::Runner::Polling, run!: nil, stop_moment: nil, running?: false,
                                                           teardown_clock: Busybee::Runner::TeardownClock.new)
        allow(Busybee::Runner).to receive(:for).and_return(runner)

        cli.run
        expect(trapped_signals).to contain_exactly("INT", "QUIT", "TERM")
      end
    end

    context "with runner wiring" do
      let(:runner) do
        instance_double(Busybee::Runner::Polling, run!: nil, stop_moment: nil, running?: false,
                                                  teardown_clock: Busybee::Runner::TeardownClock.new)
      end
      let(:cli) { described_class.new(["TestCLIWorker"]) }

      before do
        allow(cli).to receive(:trap)
        allow(Busybee::Runner).to receive(:for).and_return(runner)
      end

      it "creates a runner via Runner.for with worker classes and runtime config" do
        cli.run
        expect(Busybee::Runner).to have_received(:for).with(
          TestCLIWorker,
          runtime_config: cli.runtime_config,
          client: an_instance_of(Busybee::Client)
        )
      end

      it "calls run! on the runner" do
        cli.run
        expect(runner).to have_received(:run!)
      end

      it "passes multiple worker classes to Runner.for" do
        stub_const("SecondCLIWorker", second_worker_class)
        multi_cli = described_class.new(%w[TestCLIWorker SecondCLIWorker])
        allow(multi_cli).to receive(:trap)

        multi_cli.run

        expect(Busybee::Runner).to have_received(:for).with(
          TestCLIWorker, SecondCLIWorker,
          runtime_config: multi_cli.runtime_config,
          client: an_instance_of(Busybee::Client)
        )
      end

      it "passes worker mode from CLI flags through to RuntimeConfig" do
        mode_cli = described_class.new(["--worker-mode", "polling", "TestCLIWorker"])
        allow(mode_cli).to receive(:trap)
        mode_cli.run

        expect(Busybee::Runner).to have_received(:for).with(
          TestCLIWorker,
          runtime_config: having_attributes(worker_mode: :polling),
          client: an_instance_of(Busybee::Client)
        )
      end
    end

    # A real worker whose stop announcement fails on the thread asking for the
    # stop. The worker's run itself ends cleanly; its shutdown hook holds the run
    # until any signal's thread has died.
    context "when a stop announcement fails unrecoverably", :gateway do
      let(:cli) { described_class.new(["--worker-mode", "polling", "TestCLIWorker"]) }
      let(:traps) { {} }
      let(:started) { Concurrent::Event.new }

      around do |example|
        reporting = Thread.report_on_exception
        Thread.report_on_exception = false
        isolate_busybee_hooks { example.run }
      ensure
        Thread.report_on_exception = reporting
      end

      before do
        gateway.on(:activate_jobs) do
          sleep 0.05
          [Busybee::GRPC::ActivateJobsResponse.new(jobs: [])]
        end
        allow(cli).to receive(:client).and_return(gateway.client)
        allow(cli).to receive(:trap) { |signal, &handler| traps[signal] = handler }
        signal_threads = -> { cli.instance_variable_get(:@signal_threads) }
        on_start = started
        Busybee.on_worker_started { |_status| on_start.set }
        Busybee.on_worker_stop_requested { |_status| raise NoMemoryError, "failed to allocate memory" }
        Busybee.on_worker_shutdown { |_status| sleep 0.005 while signal_threads.call.any?(&:alive?) }
      end

      it "raises a signal thread's error out of the run" do
        Thread.new do
          started.wait(5)
          traps.fetch("TERM").call
        end

        expect { cli.run }.to raise_error(NoMemoryError, "failed to allocate memory")
        expect(Busybee::Runner.exit_immediately?).to be(true)
      end

      # The stop comes from a thread of the adopter's own, which the CLI never
      # joins, so no error reaches the CLI.
      it "exits 1 when the error never reaches the run" do
        Thread.new do
          started.wait(5)
          cli.instance_variable_get(:@runner).stop!(reason: :sigterm)
        end

        expect { cli.run }.to raise_error(SystemExit) { |exit| expect(exit.status).to eq(1) }
      end

      it "says why it exits 1" do
        Thread.new do
          started.wait(5)
          cli.instance_variable_get(:@runner).stop!(reason: :sigterm)
        end

        lines = capture_busybee_log { expect { cli.run }.to raise_error(SystemExit) }

        expect(lines.last).to eq("ERROR [busybee] Exiting process immediately due to crash")
      end

      it "still exits 1 when saying why fails" do
        Busybee.logger = Class.new { def error(_line) = raise(IOError, "closed stream") }.new
        Thread.new do
          started.wait(5)
          cli.instance_variable_get(:@runner).stop!(reason: :sigterm)
        end

        expect { expect { cli.run }.to raise_error(SystemExit) { |exit| expect(exit.status).to eq(1) } }.
          to output(/Failed to log \(IOError: closed stream\): Exiting process immediately/).to_stderr
      ensure
        Busybee.logger = nil
      end
    end

    # A real worker stopped by a trapped TERM whose on_worker_stop_requested
    # hangs on the signal's thread, with nothing wrong in the process.
    context "when a signal's stop announcement hangs", :gateway do
      let(:cli) { described_class.new(["--worker-mode", "polling", "TestCLIWorker"]) }
      let(:traps) { {} }
      let(:started) { Concurrent::Event.new }
      let(:release) { Concurrent::Event.new }

      around { |example| isolate_busybee_hooks { example.run } }

      before do
        gateway.on(:activate_jobs) do
          sleep 0.05
          [Busybee::GRPC::ActivateJobsResponse.new(jobs: [])]
        end
        allow(cli).to receive(:client).and_return(gateway.client)
        allow(cli).to receive(:trap) { |signal, &handler| traps[signal] = handler }
        Busybee.instance_variable_set(:@shutdown_wait_timeout, 200) # restored by the file's around
        on_start = started
        held = release
        Busybee.on_worker_started { |_status| on_start.set }
        Busybee.on_worker_stop_requested { |_status| held.wait(30) }
      end

      after { release.set }

      it "returns within shutdown_wait_timeout of the run's end, leaving the announcement behind" do
        Thread.new do
          started.wait(5)
          traps.fetch("TERM").call
        end
        began = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        running = Thread.new { cli.run }

        aggregate_failures do
          expect(running.join(5)).to be_truthy # bounded, so the hang costs seconds
          expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - began).to be < 2
          expect(release).not_to be_set
        end
      end

      # The run's wait for the announcement ends at the deadline, but its thread
      # resumes 0.2 s late, as a loaded machine's can.
      it "exits on its own when its thread resumes late from that wait" do
        allow(Busybee::Runner).to receive(:for).and_wrap_original do |original, *args, **kwargs|
          original.call(*args, **kwargs).tap do |runner|
            allow(runner).to receive(:await_announcement).and_wrap_original do |wait|
              wait.call.tap { sleep 0.2 }
            end
          end
        end
        Thread.new do
          started.wait(5)
          traps.fetch("TERM").call
        end

        expect { cli.run }.not_to raise_error
      end
    end

    # The watchdog ending a run in this very process: what reaches the caller is
    # an error naming the status, never an exit that would end the caller too.
    context "when a stop outlives its deadline in-process", :gateway do
      let(:cli) { described_class.new(["--worker-mode", "polling", "TestCLIWorker"]) }
      let(:traps) { {} }
      let(:started) { Concurrent::Event.new }
      let(:release) { Concurrent::Event.new }
      let(:stopping_hook) do
        held = release
        proc { |_status| held.wait(5) }
      end

      around { |example| isolate_busybee_hooks { example.run } }

      before do
        gateway.on(:activate_jobs) do
          sleep 0.05
          [Busybee::GRPC::ActivateJobsResponse.new(jobs: [])]
        end
        allow(cli).to receive(:client).and_return(gateway.client)
        allow(cli).to receive(:trap) { |signal, &handler| traps[signal] = handler }
        Busybee.instance_variable_set(:@shutdown_wait_timeout, 200) # restored by the file's around
        on_start = started
        Busybee.on_worker_started { |_status| on_start.set }
        Busybee.on_worker_stopping(&stopping_hook)
      end

      after { release.set }

      it "raises AbortStop with the stop reason's status out of run, and nothing ends the process" do
        Thread.new do
          started.wait(5)
          traps.fetch("TERM").call
        end

        expect { cli.run }.to raise_error(Busybee::CLI::AbortStop) { |error| expect(error.status).to eq(0) }
        expect(Busybee::Runner.exit_immediately?).to be(false)
      end

      it "exits with that status from main" do
        allow(described_class).to receive(:new).and_return(cli)
        Thread.new do
          started.wait(5)
          traps.fetch("TERM").call
        end

        expect { described_class.main([]) }.to raise_error(SystemExit) { |exit| expect(exit.status).to eq(0) }
      end

      # A hook that catches the exit and keeps going past the forced-exit wait.
      # It holds on until the forced exit comes, or for 2 s, ten times that wait.
      context "when a hook holds on to the command's thread" do
        let(:swallowed) { Concurrent::Event.new }
        let(:forced) { Concurrent::Event.new }
        let(:stopping_hook) do
          caught = swallowed
          exited = forced
          proc do |_status|
            sleep 5
          rescue Busybee::CLI::AbortStop
            caught.set
            exited.wait(2)
          end
        end

        before do
          stub_const("Busybee::CLI::Stopping::FORCED_EXIT_WAIT_SECONDS", 0.2)
          exited = forced
          allow(cli).to receive(:exit!) { exited.set }
          Thread.new do
            started.wait(5)
            traps.fetch("TERM").call
          end
        end

        it "never ends an in-process caller's process" do
          expect { cli.run }.to raise_error(Busybee::CLI::AbortStop)
          expect(swallowed).to be_set
          expect(cli).not_to have_received(:exit!)
        end

        it "ends the command's own process" do
          allow(described_class).to receive(:new).and_return(cli)

          expect { described_class.main([]) }.to raise_error(SystemExit)
          expect(cli).to have_received(:exit!).with(0)
        end
      end
    end
  end
end
