# frozen_string_literal: true

require "busybee/hooks/metering"
require "busybee/logging"
require "busybee/worker/shutdown"

module Busybee
  module Hooks
    # Builds the nested lambda chain used by Hooks.run_chain. Each hook receives
    # (target, perform); calling perform descends one step and returns the core's
    # value, whatever the hooks below it return. Chain owns only composition (the
    # nesting, the once-only descent, the forced continuation); what a raise means
    # is Hooks' policy, shared with the flat hook runs.
    module Chain
      # One link invocation's descent: whether the hook has yielded, and what the
      # first descent returned or raised.
      Descent = Struct.new(:called, :value, :error)
      # One propagating chain run's stop, raised over the core's error and held until the chain exits.
      Held = Struct.new(:shutdown)
      private_constant :Descent, :Held

      class << self
        # @param hooks [Array<Hash>] matching hooks, each with :callback
        # @param target [Object] the hook noun (Busybee::Job for job hooks)
        # @param core [Proc] the innermost lambda
        # @param safe [Boolean] swallow non-shutdown errors when true
        # @return [Proc] the assembled chain
        def build(hooks, target, core, safe:)
          if safe
            build_safe(hooks, target, core)
          else
            build_propagating(hooks, target, core)
          end
        end

        private

        # Propagating links (around_perform) hand errors raw to Worker's
        # perform_and_resolve rescue, which must autofail before any Shutdown
        # wrap, so they bypass protect_allowing_shutdowns. Seen from outside, the
        # chain raises what the core raised: a hook can't swallow it or raise
        # over it, except with a fire alarm, and a stop it raises over it is held
        # until the chain exits. A raise before the descent aborts; a clean
        # return without yielding is forced on, since resolving the job is the
        # only short-circuit.
        def build_propagating(hooks, target, core)
          held = Held.new
          chain = hooks.reverse.inject(core) { |next_link, hook| propagating_link(next_link, hook, target, held) }
          lambda do
            chain.call
          rescue Exception => e # rubocop:disable Lint/RescueException
            raise held.shutdown if held.shutdown && !fire_alarm?(e)

            raise
          end
        end

        def propagating_link(next_link, hook, target, held)
          lambda do
            descent = Descent.new(false)
            continuation = continuation(next_link, hook, target, descent)
            call_propagating(hook, target, continuation, descent, held)
            force_continuation(hook, continuation, target) unless descent.called
            raise descent.error if descent.error # swallowed, it still leaves

            descent.value
          end
        end

        # A propagating link's hook call: its own error raises as-is, unless it
        # arrives over an error from below, which settle_behind decides.
        def call_propagating(hook, target, continuation, descent, held)
          Metering.as_user_code { hook[:callback].call(target, continuation) }
        rescue Exception => e # rubocop:disable Lint/RescueException
          raise unless descent.error && !e.equal?(descent.error) # its own, before or after a good descent

          settle_behind(descent.error, e, target, held)
        end

        # A hook's own error raised over the error from below, which its link
        # raises next, outside the rescue, so the one from below keeps its cause;
        # every chain's rule. Its own fire alarm raises first, unless one is on
        # its way already. Its own stop (a Shutdown, or a shutdown_on match,
        # wrapped) is held for the chain's exit, unless a stop or an alarm is
        # already on its way; anything else is logged.
        def settle_behind(below, own, target, held)
          raise own if fire_alarm?(own) && !fire_alarm?(below)

          stop = stop_for(own, target) unless fire_alarm?(below) || below.is_a?(Busybee::Worker::Shutdown)
          if stop && !held.shutdown
            held.shutdown = stop
          else
            Hooks.log_swallowed_error(own, target)
          end
        end

        # own as a stop, or nil. Called inside own's rescue: classify_hook_error
        # reads it from $!, and its wrap takes it as cause.
        def stop_for(own, target)
          return own if own.is_a?(Busybee::Worker::Shutdown)
          return nil unless own.is_a?(StandardError)

          Hooks.classify_hook_error(target, safe: false)
        rescue Busybee::Worker::Shutdown => e
          e
        rescue StandardError
          nil
        end

        def fire_alarm?(error) = !error.is_a?(StandardError) && !error.is_a?(Busybee::Worker::Shutdown)
        # A stop or a fire alarm.
        def unwinding?(error) = !error.nil? && !error.is_a?(StandardError)

        # Observing links: a hook raising or not yielding must not stop the hooks
        # below it or the core. A link classifies only its own error; one passing
        # through on the way up belongs to whoever raised it. A stop or a fire
        # alarm from below leaves every link, swallowed or raised over.
        def build_safe(hooks, target, core)
          hooks.reverse.inject(classifying(core, target)) do |next_link, hook|
            safe_link(next_link, hook, target)
          end
        end

        # One observing link; its state is per invocation, so it lives inside.
        def safe_link(next_link, hook, target)
          lambda do
            descent = Descent.new(false)
            continuation = continuation(next_link, hook, target, descent)
            call_safe(hook, target, continuation, descent)
            raise descent.error if unwinding?(descent.error) # swallowed, it still leaves

            continuation.call unless descent.called # a swallowed pre-yield error must not cancel downstream
            descent.value
          end
        end

        # An observing link's hook call: its own error is classified, or, over a
        # stop or an alarm from below, settled as in every chain; an error from
        # below passes.
        def call_safe(hook, target, continuation, descent)
          Metering.as_user_code { hook[:callback].call(target, continuation) }
          force_continuation(hook, continuation, target) unless descent.called
        rescue Exception => e # rubocop:disable Lint/RescueException
          raise if e.equal?(descent.error) # identity, not class: a hook's own error after a good descent is its own
          return settle_behind(descent.error, e, target, Held.new) if unwinding?(descent.error)
          raise unless e.is_a?(StandardError)

          Hooks.classify_hook_error(target, safe: true)
        end

        # The hook's perform/continue: descends once; a repeat re-delivers the
        # first descent's value, or re-raises its error, and says so.
        def continuation(next_link, hook, target, descent)
          lambda do
            return repeated_continuation(hook, target, descent) if descent.called

            descent.called = true
            descent.value = Metering.as_busybee_code { next_link.call }
          rescue Exception => e # rubocop:disable Lint/RescueException
            descent.error ||= e
            raise
          end
        end

        def repeated_continuation(hook, target, descent)
          Logging.warn("Ignoring repeated continuation call from an around-hook#{location_suffix(hook[:callback])}",
                       target, error: descent.error)
          raise descent.error if descent.error

          descent.value
        end

        # The classification boundary, beneath every link so it exists with no
        # hooks registered: whether an error is fatal is a property of (error,
        # worker), never of who was listening. Never swallows.
        def classifying(core, target)
          lambda do
            core.call
          rescue StandardError
            Hooks.classify_hook_error(target, safe: false)
          end
        end

        # The chain always descends: run the skipped continuation, and say so.
        def force_continuation(hook, wrapped, target)
          log_forgotten_yield(hook[:callback], target)
          wrapped.call
        end

        def log_forgotten_yield(callback, target)
          Logging.warn("Forcing continuation past an around-hook that returned without yielding" \
                       "#{location_suffix(callback)}", target)
        end

        def location_suffix(callback)
          location = callback.source_location&.join(":")
          location ? " (at #{location})" : ""
        end
      end
    end
  end
end
