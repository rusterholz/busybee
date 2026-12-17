# frozen_string_literal: true

require "busybee/client/call"
require "busybee/hooks"
require "busybee/job"
require "busybee/runner/app_boundary"
require "busybee/testing/hook_registry"
require "busybee/testing/runner"
require "busybee/worker/status"

module Busybee
  module Testing
    module Helpers
      # Fires one hook moment against a carrier you built: every registered hook
      # of that type whose filters accept the carrier runs, as busybee would run
      # it there. So a spec asks "when this job fails, what does my code do?" and
      # gets the wiring and the hook body in one answer.
      #
      # @example Does a failed job reach my metrics?
      #   fire_busybee_hooks(:on_job_executed, build_test_job(type: "ship_order", status: :failed))
      #   expect(Metrics.count("jobs.failed")).to eq(1)
      module HookFiring
        CARRIERS = { job: Busybee::Job, worker: Busybee::Worker::Status, call: Busybee::Client::Call }.freeze
        PERFORM_TYPES = %i[before_perform around_perform after_perform].freeze
        AROUND_TYPES = %i[around_perform around_job_execution around_call].freeze
        OBSERVING_CHAINS = %i[around_job_execution around_call].freeze # built safe, as the runner and client build them
        BOUNDARY_SOURCES = { job: "job.busybee", worker: "worker.busybee" }.freeze

        # Errors a hook raises propagate, except from an observing chain, which
        # runs as a worker runs it: its hooks' errors logged, a Shutdown from below
        # raised. Respects without_busybee_hooks, but raises rather than run
        # nothing when it has suppressed the whole moment.
        #
        # @param type [Symbol] the hook moment, e.g. :after_perform
        # @param carrier [Busybee::Job, Busybee::Worker::Status, Busybee::Client::Call,
        #   Busybee::Testing::Runner] what the moment's hooks receive; a test worker
        #   stands in for its own status
        # @yield the continuation an around hook wraps; a no-op when omitted
        # @return the carrier given
        # @raise [ArgumentError] for an unknown moment, a carrier of the wrong
        #   kind, or a moment without_busybee_hooks has silenced entirely
        def fire_busybee_hooks(type, carrier, &continuation)
          target = HookFiring.target_for(type, carrier)
          HookFiring.refuse_silenced!(type)
          HookFiring.within_app_boundary(type, target) do
            if AROUND_TYPES.include?(type)
              Hooks.run_chain(type, target, safe: OBSERVING_CHAINS.include?(type)) do
                HookFiring.continue(target, continuation)
              end
            else
              Hooks.run(type, target)
            end
          end
          carrier
        end

        class << self
          def target_for(type, carrier)
            Hooks.hooks_for(type)
            noun = Hooks::HOOK_NOUN.fetch(type)
            carrier = carrier.status if noun == :worker && carrier.is_a?(Testing::Runner)
            return carrier if carrier.is_a?(CARRIERS.fetch(noun))

            raise ArgumentError, "#{type} hooks receive a #{CARRIERS.fetch(noun)}" \
                                 "#{' (or a test worker)' if noun == :worker}, not a #{carrier.class}"
          end

          def refuse_silenced!(type)
            return unless Hooks.hooks_for(type).empty? && HookRegistry.suppressed?(type)

            raise ArgumentError, "every #{type} hook is suppressed here by without_busybee_hooks, " \
                                 "so fire_busybee_hooks would run nothing. Fire it outside the suppression, " \
                                 "or set `without_busybee_hooks: []` on this example"
          end

          # On a job the continuation stands in for perform, so perform.call returns
          # what production's would: the job's result, a Hash the block returns
          # recorded as perform's is, or, for a worker that completes its own jobs,
          # the block's own value, recorded as nothing, unless a hook had resolved the job first.
          def continue(target, continuation)
            return continuation&.call unless target.is_a?(Busybee::Job)

            was_ready = target.ready? # read before the block, as perform's run is gated on it
            value = continuation&.call
            return (was_ready ? value : target.result) unless auto_completes?(target)

            target._record_result(value)
            target.result
          end

          # A job of no known worker completes as the gem's default does.
          def auto_completes?(job) = job.worker_class.nil? || job.worker_class.complete_job_on_success

          # The host app's boundary production fires job and worker moments in,
          # around correlating; call hooks run in whatever makes the call.
          def within_app_boundary(type, target, &)
            source = BOUNDARY_SOURCES[Hooks::HOOK_NOUN.fetch(type)]
            return correlating(type, target, &) unless source

            Runner::AppBoundary.around(source) { correlating(type, target, &) }
          end

          # The scopes production fires these moments in, so a call a hook makes
          # is attributed the same way.
          def correlating(type, target, &block)
            return Client::Call.with_worker_status(target, &block) if target.is_a?(Busybee::Worker::Status)
            return yield unless target.is_a?(Busybee::Job)

            Client::Call.with_worker_status(target.worker_status) do
              PERFORM_TYPES.include?(type) ? Client::Call.with_job(target, &block) : yield
            end
          end
        end
      end
    end
  end
end
