# frozen_string_literal: true

require "erb"
require "yaml"

require "busybee/configure"
require "busybee/durations"

module Busybee
  # Operator-specified runtime configuration, typically from CLI flags or YAML.
  #
  # Two-phase lifecycle:
  #   1. Constructed sparse (only fields the operator explicitly set)
  #   2. After resolve_for(worker_class), fully resolved through the precedence chain:
  #      per-worker RuntimeConfig → global RuntimeConfig → worker DSL → gem defaults
  #
  # Fields are divided into two groups:
  #   - Worker-scoped: participate in the full 4-level precedence chain including
  #     per-worker overrides. Passed to runner constructors.
  #   - Process-wide: global only, applied to gem-level config before runners
  #     start; a resolved config doesn't carry them.
  #
  # Runners hold the resolved config at runtime.
  class RuntimeConfig
    WORKER_SCOPED_KEYS = %i[worker_mode backpressure_delay max_jobs request_timeout max_poll_backoff
                            buffer buffer_throttle job_timeout fail_job_backoff].freeze
    # Process-wide settings, in the order the CLI applies them, --log-format first;
    # YAML may set the one in PROCESS_WIDE_YAML_KEYS, the rest are CLI flags only.
    PROCESS_WIDE_SETTINGS = %i[log_format worker_name cluster_address shutdown_wait_timeout].freeze
    PROCESS_WIDE_YAML_KEYS = %i[shutdown_wait_timeout].freeze
    PROCESS_WIDE_FLAGS = (PROCESS_WIDE_SETTINGS - PROCESS_WIDE_YAML_KEYS).freeze
    # Top-level keys allowed in YAML config.
    VALID_YAML_KEYS = (WORKER_SCOPED_KEYS + PROCESS_WIDE_YAML_KEYS + %i[workers]).freeze
    # Each YAML key's reader, the one its Busybee.* setter (or flag) uses.
    YAML_READERS = {
      worker_mode: ->(_, value) { coerce_symbol!(value, Configure::VALID_WORKER_MODES, "worker mode") },
      max_jobs: ->(key, value) { Configure.validate_positive_integer!(key, value) },
      buffer: ->(_, value) { Configure.boolean_from(value) },
      buffer_throttle: ->(key, value) { Configure.validate_buffer_throttle!(key, value) },
      **(WORKER_SCOPED_KEYS - %i[worker_mode max_jobs buffer buffer_throttle] + PROCESS_WIDE_YAML_KEYS).to_h do |key|
        [key, ->(name, value) { Durations.validate!(name, value, surface: :yaml) }]
      end
    }.freeze
    private_constant :YAML_READERS

    # Parses a YAML config file, ERB rendered first, into kwargs for RuntimeConfig.new(**result),
    # each value validated and converted as its Busybee.* setter would; raises ArgumentError.
    def self.parse_yaml(path)
      raw = YAML.safe_load(render_erb(path), filename: path) || {}
      raise ArgumentError, "YAML config must be a mapping of settings, got #{raw.class}" unless raw.is_a?(Hash)

      result = {}
      raw.each do |key, value|
        sym_key = key.to_s.to_sym
        validate_yaml_key!(sym_key)
        if sym_key == :workers
          result[:workers] = parse_workers(value)
        else
          result[sym_key] = validate_yaml_value!(sym_key, value)
        end
      end

      refuse_unbuffered_throttles!(result)
    end

    # The file as its ERB renders it; the filename puts the file's own line in a template error.
    def self.render_erb(path) = ERB.new(File.read(path), trim_mode: "-").tap { |erb| erb.filename = path }.result
    private_class_method :render_erb

    def self.validate_yaml_key!(key)
      if PROCESS_WIDE_FLAGS.include?(key)
        raise ArgumentError, "#{key} is CLI-only and cannot be set in YAML. Use the corresponding CLI flag instead."
      end
      return if VALID_YAML_KEYS.include?(key)

      raise ArgumentError,
            "Unrecognized YAML key: #{key}. Valid keys: #{VALID_YAML_KEYS.join(', ')}"
    end
    private_class_method :validate_yaml_key!

    # The value as one of valid_set's Symbols, or ArgumentError naming the label.
    def self.coerce_symbol!(value, valid_set, label)
      sym = value.to_s.to_sym
      return sym if valid_set.include?(sym)

      raise ArgumentError,
            "Invalid #{label}: #{value.inspect}. Valid: #{valid_set.map(&:inspect).join(', ')}"
    end

    # A YAML value read by the validator its Busybee.* setter uses, so YAML accepts
    # and refuses what the setter does, warning with YAML's own remedy.
    def self.validate_yaml_value!(key, value)
      reader = YAML_READERS[key]
      value.nil? || reader.nil? ? value : reader.call(key, value) # an empty YAML value leaves the key unset
    end
    private_class_method :validate_yaml_value!

    def self.parse_workers(workers_list)
      return {} unless workers_list
      unless workers_list.is_a?(Array)
        raise ArgumentError, "workers must be a list of worker class names, got #{workers_list.class}"
      end

      workers_list.each_with_object({}) do |entry, acc|
        name, overrides = case entry
                          when String then [entry, {}]
                          when Hash   then extract_worker_entry(entry)
                          else
                            raise ArgumentError, "Each workers entry must be a worker class name or a mapping, " \
                                                 "got #{entry.inspect} (#{entry.class})"
                          end
        validate_worker_override_keys!(name, overrides)
        acc[name.to_s] = parse_worker_overrides(name, overrides)
      end
    end
    private_class_method :parse_workers

    def self.parse_worker_overrides(worker_name, overrides)
      overrides.to_h { |key, value| [key, validate_yaml_value!(key, value)] }
    rescue ArgumentError => e
      raise ArgumentError, "#{worker_name}: #{e.message}"
    end
    private_class_method :parse_worker_overrides

    # The streaming DSL's rule, no buffer_throttle beside buffer: false: at the top level, and for
    # each worker's own buffer_throttle under its own buffer or else the top level's. A top-level
    # buffer_throttle stays a default for the buffered workers. Returns result.
    def self.refuse_unbuffered_throttles!(result)
      [[nil, result], *result.fetch(:workers, {})].each do |worker, values|
        buffer = [values[:buffer], (result[:buffer] if worker)].compact.first
        next unless buffer == false && !values[:buffer_throttle].nil?

        raise ArgumentError, "#{"#{worker}: " if worker}buffer_throttle cannot be set when buffer is false: " \
                             "there is no buffer to throttle"
      end
      result
    end
    private_class_method :refuse_unbuffered_throttles!

    # A worker entry hash comes in two forms depending on YAML indentation:
    #   Nested:  { "Worker" => { "max_jobs" => 32 } }
    #   Flat:    { "Worker" => nil, "max_jobs" => 32 }
    def self.extract_worker_entry(hash)
      first_key, first_value = hash.first
      overrides = first_value.is_a?(Hash) ? first_value : hash.compact
      [first_key, overrides.transform_keys { |key| key.to_s.to_sym }]
    end
    private_class_method :extract_worker_entry

    def self.validate_worker_override_keys!(worker_name, overrides)
      unknown = overrides.keys - WORKER_SCOPED_KEYS
      return if unknown.empty?

      raise ArgumentError,
            "Unrecognized override keys for #{worker_name}: #{unknown.join(', ')}. " \
            "Valid keys: #{WORKER_SCOPED_KEYS.join(', ')}"
    end
    private_class_method :validate_worker_override_keys!

    # Worker-scoped fields (CLI: worker_mode only; all configurable via YAML)
    attr_reader :worker_mode, :backpressure_delay, :max_jobs, :request_timeout, :max_poll_backoff,
                :buffer, :buffer_throttle, :job_timeout, :fail_job_backoff

    # Process-wide fields
    attr_reader :log_format, :worker_name, :cluster_address, :shutdown_wait_timeout

    def initialize(worker_mode: nil, backpressure_delay: nil, max_jobs: nil, # rubocop:disable Metrics/AbcSize,Metrics/ParameterLists
                   request_timeout: nil, max_poll_backoff: nil, buffer: nil, buffer_throttle: nil,
                   job_timeout: nil, fail_job_backoff: nil,
                   log_format: nil, worker_name: nil, cluster_address: nil, shutdown_wait_timeout: nil,
                   workers: {})
      @worker_mode = coerce_symbol!(worker_mode, Configure::VALID_WORKER_MODES, "worker mode") if worker_mode
      @backpressure_delay = backpressure_delay
      @max_jobs = max_jobs
      @request_timeout = request_timeout
      @max_poll_backoff = max_poll_backoff
      @buffer = buffer
      @buffer_throttle = buffer_throttle
      @job_timeout = job_timeout
      @fail_job_backoff = fail_job_backoff
      @shutdown_wait_timeout = shutdown_wait_timeout
      @log_format = Configure.one_of!(:log_format, log_format, Configure::VALID_LOG_FORMATS) if log_format
      @worker_name = worker_name
      @cluster_address = cluster_address
      @workers = workers.each_with_object({}) do |(name, overrides), validated|
        if overrides[:worker_mode]
          mode = coerce_symbol!(overrides[:worker_mode], Configure::VALID_WORKER_MODES, "worker mode")
          overrides = overrides.merge(worker_mode: mode)
        end
        validated[name.to_s] = overrides
      end
    end

    # Resolves configuration for a specific worker class through the full
    # precedence chain. Returns a new RuntimeConfig with every worker-scoped
    # field populated, each through 4 levels:
    #   1. Per-worker RuntimeConfig override (highest priority)
    #   2. Global RuntimeConfig value
    #   3. Worker DSL (worker_class.configuration)
    #   4. Gem default (lowest priority)
    #
    # Process-wide fields stay out: the CLI applies them to Busybee, which holds them.
    def resolve_for(worker_class) # rubocop:disable Metrics/AbcSize
      wo = @workers[worker_class.name] || {}
      dsl = worker_class.configuration

      # rubocop:disable Layout/HashAlignment, Layout/LineLength
      self.class.new(
        worker_mode:        first_non_nil(wo[:worker_mode], @worker_mode, dsl.worker_mode, Busybee.default_worker_mode),
        backpressure_delay: first_non_nil(wo[:backpressure_delay], @backpressure_delay, dsl.backpressure_delay, Busybee.default_backpressure_delay),
        max_jobs:           first_non_nil(wo[:max_jobs], @max_jobs, dsl.polling_config[:max_jobs], Busybee.default_max_jobs),
        request_timeout:    first_non_nil(wo[:request_timeout], @request_timeout, dsl.polling_config[:request_timeout], Busybee.default_polling_request_timeout),
        max_poll_backoff:   first_non_nil(wo[:max_poll_backoff], @max_poll_backoff, dsl.polling_config[:max_poll_backoff], Busybee.default_max_poll_backoff),
        buffer:     first_non_nil(wo[:buffer], @buffer, dsl.streaming_config[:buffer], Busybee.default_buffer),
        buffer_throttle:    first_non_nil(wo[:buffer_throttle], @buffer_throttle, dsl.streaming_config[:buffer_throttle], Busybee.default_buffer_throttle),
        job_timeout:        first_non_nil(wo[:job_timeout], @job_timeout, dsl.job_timeout, Busybee.default_job_timeout),
        fail_job_backoff:            first_non_nil(wo[:fail_job_backoff], @fail_job_backoff, dsl.fail_job_backoff, Busybee.default_fail_job_backoff)
      )
      # rubocop:enable Layout/HashAlignment, Layout/LineLength
    end

    # Convenience method for runner consumption. Returns polling-relevant fields
    # as a hash matching the shape expected by client.with_each_job.
    def polling_options = { max_jobs: @max_jobs, request_timeout: @request_timeout, job_timeout: @job_timeout }

    private

    def first_non_nil(*values) = values.find { |v| !v.nil? }

    def coerce_symbol!(...) = self.class.coerce_symbol!(...)
  end
end
