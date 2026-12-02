# frozen_string_literal: true

require "grpc"

require "busybee/configure"
require "busybee/job/activation"

module Busybee
  module Hooks
    # What the prefilter kwargs accept, and what each carrier can actually hold
    # at the moment a given hook fires. Registration checks a filter against
    # both, so one that could never match is refused at boot instead of quietly
    # never firing.
    module Filters
      # gRPC's own status set, so an upgrade there cannot leave this behind.
      GRPC_STATUSES = ::GRPC::Core::StatusCodes.constants.map { |name| name.to_s.downcase.to_sym }.freeze

      # The RPCs busybee itself issues, not the gateway's full descriptor list,
      # whose other calls would accept filters that can never fire.
      RPCS = %i[
        activate_jobs assign_process_instance_business_id broadcast_signal cancel_process_instance complete_job
        create_process_instance deploy_resource fail_job publish_message
        resolve_incident set_variables stream_activated_jobs throw_error
        update_job_priority update_job_retries update_job_timeout
      ].freeze

      JOB_STATUSES = %i[ready complete failed error].freeze
      JOB_SOURCES = Job::Activation::VALID_SOURCES
      WORKER_MODES = Configure::VALID_WORKER_MODES
      CALL_STATUSES = %i[pending succeeded errored].freeze

      # Filter keys per noun, as [domain, vocabulary]. A nil vocabulary is an
      # open one: job types, process ids, worker classes and stop reasons are
      # all supplied by the adopter, so only the domain can be checked.
      FILTERS = {
        job: {
          job_type: [:name], worker_class: [:class], status: [:name, JOB_STATUSES],
          bpmn_process_id: [:name], source: [:name, JOB_SOURCES],
          buffered: [:boolean], error: [:error]
        }.freeze,
        worker: {
          worker_class: [:class], job_type: [:name], worker_mode: [:name, WORKER_MODES],
          reason: [:name], error: [:error]
        }.freeze,
        call: {
          rpc: [:name, RPCS], status: [:name, CALL_STATUSES],
          grpc_status: [:name, GRPC_STATUSES], error: [:error]
        }.freeze
      }.freeze

      # Where a hook's moment narrows its noun's vocabulary. Around-hooks are
      # here because filters are read when hooks are SELECTED, before the work
      # runs, so they see the entry state, never the outcome. `[nil]` means the
      # reader is always nil there, which only `error: false` can match.
      MOMENTS = {
        before_perform: { status: %i[ready], error: [nil] },
        around_perform: { status: %i[ready], error: [nil] },
        on_job_activated: { status: %i[ready], error: [nil] },
        # Its mirror: the job was handed back unworked, so it never resolved
        # and never errored. status: stays accepted for parity with its
        # siblings even though only one value can match.
        on_job_not_executed: { status: %i[ready], error: [nil] },
        around_job_execution: { status: %i[ready], error: [nil] },
        before_call: { status: %i[pending], grpc_status: [nil], error: [nil] },
        around_call: { status: %i[pending], grpc_status: [nil], error: [nil] },
        after_call: { status: %i[succeeded errored] },
        on_worker_started: { reason: [nil], error: [nil] },
        on_worker_stop_requested: { error: [nil] }
      }.freeze

      # Matchers each domain accepts; String and Symbol are interchangeable throughout.
      SHAPES = {
        name: [String, Symbol, Regexp].freeze,
        class: [Module, String, Symbol, Regexp].freeze,
        boolean: [TrueClass, FalseClass].freeze
      }.freeze

      # Matching is busybee's own code, and the classes and errors it reads are
      # the adopter's: it calls none of their methods, only these, bound.
      IS_A = Module.instance_method(:===)
      MODULE_NAME = Module.instance_method(:name)
      MODULE_LTE = Module.instance_method(:<=)
      CLASS_OF = Kernel.instance_method(:class)
      PATTERN_MATCH = Regexp.instance_method(:match?)
      private_constant :IS_A, :MODULE_NAME, :MODULE_LTE, :CLASS_OF, :PATTERN_MATCH

      class << self
        # ====== Matching ======

        # Test whether a filter matches a value. Arrays match any element. A
        # Module value (a worker class) matches a Module filter it is or
        # descends from, mixins included, and a name filter by its own name;
        # any other value matches by name, or by equality for booleans.
        def match?(filter, value)
          return filter.any? { |element| match?(element, value) } if kind?(filter, Array)

          kind?(value, Module) ? class_match?(filter, value) : value_match?(filter, value)
        end

        # The error: filter describes the error, or its absence. With no error
        # present only `false` matches, every other matcher requires one; an
        # Array matches if any element does.
        def error_match?(filter, error)
          return nil.equal?(error) if filter == false
          return false if nil.equal?(error)
          return filter.any? { |element| error_match?(element, error) } if kind?(filter, Array)

          present_error_match?(filter, error)
        end

        # Whether all of a hook's filters match the target. Keys are read off the
        # carrier by public_send. Empty filters match everything (vacuous truth).
        def matches?(hook, target)
          hook[:filters].all? { |key, filter| filter_match?(key, filter, attribute(target, key)) }
        end

        # Per-key matcher dispatch: :error gets its semantic table; every other
        # key goes through the generic match.
        def filter_match?(key, filter, value) = key == :error ? error_match?(filter, value) : match?(filter, value)

        # A missing key reads as nil, so a filter can say "only when this is set".
        def attribute(target, key) = target.respond_to?(key) ? target.public_send(key) : nil

        # ====== Registration-time validation ======

        # Refuse a Proc, and a filter that cannot match anything the carrier will
        # hold when this hook fires.
        def validate!(type, noun, filters)
          return if filters.empty?

          allowed = FILTERS.fetch(noun)
          unknown = filters.keys - allowed.keys
          unless unknown.empty?
            raise ArgumentError, "Unknown filter(s) for #{type}: #{unknown.join(', ')}. " \
                                 "Allowed: #{allowed.keys.join(', ')}"
          end

          filters.each { |key, filter| validate_value!(type, key, filter, allowed.fetch(key)) }
        end

        private

        def value_match?(filter, value)
          case filter
          when Module then false
          when Regexp then name?(value) && PATTERN_MATCH.bind_call(filter, value.to_s)
          when String, Symbol then name?(value) && filter.to_s == value.to_s
          else filter == value
          end
        end

        # A name filter sees the exact name, nil for an anonymous class.
        def class_match?(filter, klass)
          case filter
          when Module then MODULE_LTE.bind_call(klass, filter) == true
          when Regexp then pattern_match?(filter, MODULE_NAME.bind_call(klass))
          when String, Symbol then MODULE_NAME.bind_call(klass) == filter.to_s
          else false
          end
        end

        # Name-domain matchers (String/Regexp) see only the error's own class
        # name, never its ancestry; hierarchy matching takes the live
        # Class/Module, mirroring rescue.
        def present_error_match?(filter, error)
          case filter
          when true then true
          when Module then kind?(error, filter)
          when String then error_class_name(error) == filter
          when Regexp then pattern_match?(filter, error_class_name(error))
          else false
          end
        end

        def kind?(value, mod) = IS_A.bind_call(mod, value)
        def name?(value) = kind?(value, String) || kind?(value, Symbol)
        def pattern_match?(pattern, name) = !name.nil? && PATTERN_MATCH.bind_call(pattern, name)
        def error_class_name(error) = (MODULE_NAME.bind_call(CLASS_OF.bind_call(error)) if kind?(error, Kernel))

        def validate_value!(type, key, filter, spec)
          refuse_procs!(type, key, filter)
          domain, vocabulary = spec
          domain == :error ? validate_error_filter!(filter) : validate_shape!(type, key, filter, domain)
          validate_reachable!(type, key, filter, MOMENTS.dig(type, key) || vocabulary)
        end

        def validate_shape!(type, key, filter, domain)
          return filter.each { |element| validate_shape!(type, key, element, domain) } if kind?(filter, Array)
          return if SHAPES.fetch(domain).any? { |shape| kind?(filter, shape) }

          raise ArgumentError,
                "#{type} filter #{key}: #{filter.inspect} cannot express a match. " \
                "#{key}: accepts #{readable(SHAPES.fetch(domain))}, or an Array of these."
        end

        def validate_reachable!(type, key, filter, values)
          return if values.nil?
          return filter.each { |element| validate_reachable!(type, key, element, values) } if kind?(filter, Array)
          return if reachable?(key, filter, values)

          raise ArgumentError,
                "#{type} filter #{key}: #{filter.inspect} can never match. " \
                "#{key} is #{readable(values.map(&:inspect))} when #{type} fires."
        end

        def reachable?(key, filter, values) = values.any? { |value| filter_match?(key, filter, value) }

        def refuse_procs!(type, key, filter)
          return filter.each { |element| refuse_procs!(type, key, element) } if kind?(filter, Array)
          return unless kind?(filter, Proc)

          raise ArgumentError, "#{type} filter #{key}: takes no Proc. Match a literal, Regexp or Class, " \
                               "and test anything else inside the hook."
        end

        # Loudly, at registration: an implausible matcher would otherwise never fire.
        def validate_error_filter!(filter)
          case filter
          when true, false, Module, String, Regexp then nil
          when Array then filter.each { |element| validate_error_filter!(element) }
          when nil
            raise ArgumentError,
                  "error: does not accept nil inside an array; use `error: false` to match \"no error\""
          else
            raise ArgumentError,
                  "error: accepts true/false, an exception Class or Module, a String or Regexp " \
                  "(matched against the error's class name), or an Array of these; " \
                  "got #{filter.inspect}"
          end
        end

        def readable(items) = items.one? ? items.first.to_s : "#{items[0..-2].join(', ')} or #{items.last}"
      end
    end
  end
end
