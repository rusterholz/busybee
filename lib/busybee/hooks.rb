# frozen_string_literal: true

require "busybee/hooks/chain"
require "busybee/hooks/filters"
require "busybee/hooks/metering"
require "busybee/logging"
require "busybee/worker/shutdown"

module Busybee
  # Hook registration, storage and invocation; prefiltering lives in Filters.
  module Hooks
    # Declared per noun; each callback receives its noun's carrier.
    HOOK_TYPES = %i[
      before_perform around_perform after_perform
      on_job_activated on_job_executed on_job_not_executed around_job_execution
      on_worker_started on_worker_stop_requested on_worker_stopping on_worker_shutdown
      before_call around_call after_call
    ].freeze

    # Explicit, not derived from the name: the perform triple is named for the
    # usercode lifecycle, but its carrier, and so its filter noun, is the Job.
    HOOK_NOUN = {
      before_perform: :job, around_perform: :job, after_perform: :job,
      on_job_activated: :job, on_job_executed: :job, on_job_not_executed: :job,
      around_job_execution: :job,
      on_worker_started: :worker, on_worker_stop_requested: :worker,
      on_worker_stopping: :worker, on_worker_shutdown: :worker,
      before_call: :call, around_call: :call, after_call: :call
    }.freeze

    # Moments whose remaining hooks stand down once one of them settles the
    # carrier, by the carrier predicate that says it is still open.
    STANDS_DOWN = { before_perform: :ready? }.freeze

    class << self
      # ====== Hook storage ======

      # @return [Array] the hooks array for the given type
      def hooks_for(type)
        unless HOOK_TYPES.include?(type)
          raise ArgumentError, "Unknown hook type: #{type.inspect}. Expected one of: #{HOOK_TYPES.join(', ')}"
        end

        registry[type]
      end

      # ====== Registration ======

      # Register a hook; each per-type registration method below calls this.
      #
      # @param type [Symbol] one of HOOK_TYPES
      # @param filters [Hash] optional prefilter kwargs
      # @param callback [Proc] the hook block
      # @raise [ArgumentError] on a filter that could never match
      def register(type, callback, **filters)
        raise ArgumentError, "#{type} requires a block" unless callback

        filters = filters.compact # a nil filter value means "don't filter on this key"
        Filters.validate!(type, HOOK_NOUN.fetch(type), filters)
        hooks_for(type) << { callback: callback, filters: filters }
      end

      # One registration method per hook type, each taking filter kwargs and a block.
      # Busybee delegates them all here; call them through Busybee.
      HOOK_TYPES.each do |type|
        define_method(type) do |**filters, &callback|
          register(type, callback, **filters)
        end
      end

      # ====== Invocation ======

      # Fires one non-around moment's matching hooks in registration order, for
      # every runtime site and fire_busybee_hooks alike. Error semantics live
      # in protect_allowing_shutdowns.
      #
      # @return [Integer] matching hooks a STANDS_DOWN moment skipped (else 0)
      def run(type, target, safe: false)
        hooks = matching_hooks(type, target)
        open = STANDS_DOWN[type]
        armed = open && hooks.any? && target.public_send(open) # a target settled on entry fires them all
        hooks.each_with_index do |hook, index|
          return hooks.size - index if armed && !target.public_send(open)

          protect_allowing_shutdowns(target, safe: safe) { Metering.as_user_code { hook[:callback].call(target) } }
        end
        0
      end

      # Whether a moment the target never reached would have fired a hook; the
      # short-circuit report asks it of a resolved job. Keys the moment pins
      # (Filters::MOMENTS) read as met: the target has moved past them.
      def would_fire?(type, target)
        pinned = Filters::MOMENTS.fetch(type, {}).keys
        hooks_for(type).any? { |hook| Filters.matches?({ filters: hook[:filters].except(*pinned) }, target) }
      end

      # Catch-and-classify for a firing hook. Propagating chains (around_perform)
      # bypass it: their errors classify later, at perform_and_resolve's rescue, so
      # autofail runs before the Shutdown wrap.
      def protect_allowing_shutdowns(target, safe:)
        yield
      rescue StandardError
        classify_hook_error(target, safe: safe)
      end

      # The one error policy for a firing hook's error, so it can't drift between
      # invocation sites; separate from the catch above for Chain, which must
      # catch first. MUST be called from within a StandardError rescue (a
      # Shutdown never gets here).
      def classify_hook_error(target, safe:)
        error = $! # in flight: the bare raises re-raise it, the Shutdown wrap takes it as .cause
        worker_class = Filters.attribute(target, :worker_class)
        raise Busybee::Worker::Shutdown.new(worker_class: worker_class) if
          Busybee::Worker::Shutdown.triggered_by?(error, worker_class)
        raise unless safe

        log_swallowed_error(error, target)
      end

      # Log a swallowed hook error, with the first backtrace frame so the operator
      # can locate the offending hook from a single log line.
      def log_swallowed_error(error, target)
        location = error.backtrace&.first
        suffix = location ? ", at #{location}" : ""
        Logging.error("Ignoring error raised by a hook#{suffix}", target, error: error)
      end

      # Run an around-hook chain wrapping a core block; callbacks receive
      # (target, perform). Returns nothing: a core whose outcome matters records
      # it on its carrier.
      #
      # @return [nil]
      def run_chain(type, target, safe: false, &core)
        Chain.build(matching_hooks(type, target), target, core, safe: safe).call
        nil
      end

      private

      def matching_hooks(type, target)
        hooks_for(type).select { |hook| Filters.matches?(hook, target) }
      end

      # Registrations by type. Private, and the seam Busybee::Testing scopes it through.
      attr_accessor :registry
    end

    self.registry = HOOK_TYPES.to_h { |type| [type, []] }
  end
end
