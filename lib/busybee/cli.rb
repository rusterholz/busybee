# frozen_string_literal: true

require "active_support/core_ext/module/delegation"
require "concurrent"
require "logger"
require "optparse"

require "busybee/cli/abort_stop"
require "busybee/cli/load_environment"
require "busybee/cli/log_formatter"
require "busybee/cli/stopping"
require "busybee/cli/watchdog"
require "busybee/client"
require "busybee/configure"
require "busybee/error"
require "busybee/logging"
require "busybee/runner"
require "busybee/runtime_config"
require "busybee/version"
require "busybee/worker"

module Busybee
  class CLI
    include Stopping

    attr_reader :runtime_config, :worker_class_names, :worker_classes

    # Signals we trap to begin a graceful stop.
    STOP_SIGNALS = %w[INT QUIT TERM].freeze
    delegate :exit_immediately?, :exit_immediately_reason, to: :"Busybee::Runner", private: true

    # The command's entry point, the one place it exits on a stop it abandoned,
    # and the one run that owns the process.
    def self.main(args)
      new(args).run(owns_process: true)
    rescue AbortStop => e
      exit(e.status)
    end

    def initialize(args)
      @signalled = Concurrent::AtomicBoolean.new(false) # before any trap can fire
      @exiting = Concurrent::AtomicBoolean.new(false) # whoever sets it ends the process
      @run_left = Concurrent::Event.new # the run's thread is out of run_to_exit
      @abandoned = Concurrent::IVar.new # the watchdog's AbortStop, once it has one
      @worker_class_names = []
      @parsed_options = {}
      parse_options!(args.dup)
      install_logger!
      extract_workers_from_yaml! if @parsed_options[:config_file]
      build_config!
      apply_global_config!
      LoadEnvironment.call
      report_credentials_address!
      load_workers!
    end

    # Runs the loaded workers until they stop, then, if the process must exit
    # immediately, says why and exits 1: the error struck somewhere that raised
    # nothing here. A stop past its teardown deadline is abandoned, raising
    # AbortStop; with owns_process: (CLI.main's), a stop that won't let go
    # ends the process outright.
    def run(owns_process: false)
      @owns_process = owns_process
      @run_thread = Thread.current
      @runner = Runner.for(*@worker_classes, runtime_config: @runtime_config, client: client)
      setup_signal_handlers!
      @watchdog = Watchdog.new(watched_runners) { abandon_stop }.arm!
      begin
        run_to_exit
      ensure
        @run_left.set
      end
      return unless exit_immediately?

      Logging.error("Exiting process immediately due to #{exit_immediately_reason}")
      exit(1)
    end

    private

    def client = @client ||= Busybee::Client.new

    # The process's logger until one is configured, Rails' included. stdout is
    # synced, or a pipe holds every line until exit.
    def install_logger!
      $stdout.sync = true
      Busybee._default_logger = Logger.new($stdout, level: :info, formatter: LogFormatter.new)
    end

    # A file it can't read or use is logged, then raised, for Ruby's own report and exit 1.
    def extract_workers_from_yaml!
      begin
        @yaml_kwargs = RuntimeConfig.parse_yaml(@parsed_options[:config_file])
      rescue StandardError, ScriptError => e # ScriptError: Ruby in the ERB that doesn't parse
        Logging.error(config_file_failure, error: e)
        raise
      end
      @worker_class_names = (@yaml_kwargs[:workers] || {}).keys
    end

    # The process-wide flags given win over the YAML's kwargs.
    def build_config!
      %i[worker_mode log_format].each do |field| # the flags RuntimeConfig coerces, read alone to name a refusal
        value = @parsed_options[field]
        logging_refusal(field) { RuntimeConfig.new(field => value) } if value
      end
      flags = @parsed_options.slice(*RuntimeConfig::PROCESS_WIDE_FLAGS).compact
      @runtime_config = RuntimeConfig.new(**(@yaml_kwargs ? @yaml_kwargs.merge(flags) : @parsed_options))
    end

    def load_workers!
      raise Busybee::NoWorkersSpecified, "No worker classes specified" if @worker_class_names.empty?

      @worker_classes = @worker_class_names.map do |name|
        Kernel.const_get(name)
      rescue NameError => e
        raise Busybee::WorkerNotFound, "Could not load worker class '#{name}': #{e.message}"
      end
    end

    def parse_options!(args)
      option_parser.parse!(args)
      @worker_class_names = args
      validate_config_exclusions!
    end

    def validate_config_exclusions!
      return unless @parsed_options[:config_file]

      if @parsed_options[:worker_mode]
        raise ArgumentError, "--config and --worker-mode are mutually exclusive. " \
                             "Set worker_mode in the YAML config file instead."
      end

      return if @worker_class_names.empty?

      raise ArgumentError, "--config and positional worker args are mutually exclusive. " \
                           "List workers in the YAML config file instead."
    end

    def option_parser
      OptionParser.new do |opts|
        opts.banner = "Usage: busybee [options] WorkerClass [WorkerClass ...]"

        opts.on("-v", "--version", "Print version and exit") do
          puts Busybee::VERSION
          exit
        end

        opts.on("-h", "--help", "Print this help message and exit") do
          puts opts
          exit
        end

        opts.on("-c", "--config FILE", "YAML configuration file") do |file|
          @parsed_options[:config_file] = file
        end

        opts.on("-m", "--worker-mode MODE", "Worker mode (#{Configure::VALID_WORKER_MODES.join(', ')})") do |mode|
          @parsed_options[:worker_mode] = mode.to_sym
        end

        process_wide_options(opts)
      end
    end

    def process_wide_options(opts)
      opts.on("-l", "--log-format FORMAT", "Log format (#{Configure::VALID_LOG_FORMATS.join(', ')})") do |format|
        @parsed_options[:log_format] = format.to_sym
      end

      opts.on("-n", "--worker-name NAME", "Worker name for identification") do |name|
        @parsed_options[:worker_name] = name
      end

      opts.on("-a", "--cluster-address ADDR", "Cluster address (host:port)") do |addr|
        @parsed_options[:cluster_address] = addr
      end
    end

    # Applies process-wide flags and YAML's shutdown_wait_timeout before the app loads,
    # as Sidekiq does, so the app has the last word: a value it set ahead of the command
    # stands, and Rails config or an initializer replaces the flag's after.
    def apply_global_config!
      RuntimeConfig::PROCESS_WIDE_SETTINGS.each { |field| apply_global_setting!(field) }
    end

    # Logged after the app's value is back, so a --log-format giving way logs in the one kept.
    def apply_global_setting!(field)
      value = @runtime_config.public_send(field)
      return unless value

      source = setting_source(field)
      validated = RuntimeConfig::PROCESS_WIDE_YAML_KEYS.include?(field) # read at parse, warning in YAML's words
      configured, flagged = logging_refusal(field) { Busybee._apply_from_cli(field, value, source, validated:) }
      return if configured.nil? || Busybee._same_setting?(configured, flagged)

      Logging.info("Overriding #{source} #{flagged.inspect} with Busybee.#{field} #{configured.inspect}")
    end

    # A value its setter or RuntimeConfig refuses is logged under where it came from,
    # then raised, for Ruby's own report and exit 1.
    def logging_refusal(field)
      yield
    rescue ArgumentError => e
      yaml = RuntimeConfig::PROCESS_WIDE_YAML_KEYS.include?(field)
      Logging.error(yaml ? config_file_failure : "Failed to apply #{setting_source(field)}", error: e)
      raise
    end

    def config_file_failure = "Failed to load config file #{@parsed_options[:config_file]}"

    # How a log line names where a process-wide value came from: its flag, or its YAML key.
    def setting_source(field)
      RuntimeConfig::PROCESS_WIDE_YAML_KEYS.include?(field) ? "YAML #{field}" : "--#{field.to_s.tr('_', '-')}"
    end

    # An assigned credentials object keeps its own address, so a --cluster-address
    # still in place gives way to it too; one the Railtie built carries the flag's.
    def report_credentials_address!
      source, flagged = Busybee._cli_source(:cluster_address)
      address = Busybee.credentials&.cluster_address
      return if source.nil? || address.nil? || address == flagged

      Logging.info("Overriding #{source} #{flagged.inspect} " \
                   "with Busybee.credentials.cluster_address #{address.inspect}")
    end
  end
end
