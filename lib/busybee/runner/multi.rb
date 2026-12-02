# frozen_string_literal: true

require "concurrent"

require "busybee/logging"
require "busybee/runner"
require "busybee/runtime_config"
require "busybee/worker/shutdown"

module Busybee
  class Runner
    # Multi runner: manages multiple worker types in a single process.
    # Each worker gets its own child runner (Polling/Streaming/Hybrid) running
    # in a dedicated thread via Concurrent::FixedThreadPool.
    #
    # Provides the same interface as single-worker runners (run!, stop!, kill!)
    # so the CLI can treat all runner types uniformly.
    class Multi < Runner
      attr_reader :runners

      def initialize(worker_classes, runtime_config: nil, client: nil)
        super(client: client)
        runtime_config ||= RuntimeConfig.new
        @runners = worker_classes.map do |worker_class|
          resolved = runtime_config.resolve_for(worker_class)
          Runner.for(worker_class, runtime_config: resolved, client: @client)
        end
        @thread_pool = Concurrent::FixedThreadPool.new(worker_classes.length)
        @thread_error = Concurrent::AtomicReference.new(nil)
        @children_returned = Concurrent::CountDownLatch.new(@runners.length)
        @runners.each { |runner| runner.when_stop_claimed { |claimer| close_intake_beside(claimer) } }

        check_connection_pool_size(worker_classes)
      end

      # Waits for every child's run! however long its perform takes, then for the
      # pool's cascades only until the last child's teardown deadline: a cascade
      # stuck in a sibling's on_worker_stop_requested is left behind.
      def run!
        return if stopping?
        return unless @run_state.compare_and_set(nil, :accepted) # one-shot, mirroring Runner#start!

        begin
          post_runners_to_pool
          @children_returned.wait
          @thread_pool.wait_for_termination(children_seconds_left)

          err = @thread_error.get
          raise err if err
        ensure
          @run_state.set(:finished)
        end
      end

      # Transparent: no worker hooks of its own, so it wins the reason gate directly,
      # not through super's T1. Every child's intake closes first; then each
      # child's T1 runs in turn on this thread, under the same reason.
      def stop!(reason: :signal)
        @stop_reason.compare_and_set(nil, reason)
        @runners.each { |runner| runner.stop_intake!(reason: reason) }
        @thread_pool.shutdown
        @runners.each { |runner| runner.finish_stop!(reason: reason) }
      end

      def stopping?
        @runners.all?(&:stopping?)
      end

      def abandon_stop!
        super
        @runners.each(&:abandon_stop!)
      end

      def kill!(reason: :kill)
        super
        @runners.each { |runner| runner.kill!(reason: reason) }
        @thread_pool.kill
      end

      private

      # Two layers, because how hard to tear down depends on what killed the
      # child. A recoverable error or a Shutdown leaves the process well enough to drain, so
      # the container stops gracefully. Below that line (NoMemoryError,
      # SystemStackError) a graceful stop would spend its time on the very
      # calls about to fail again, so the siblings are killed instead. Without
      # the second layer the pool thread would die silently: nothing logged, no
      # cascade, and wait_for_termination never returning.
      def post_runners_to_pool
        posted = 0
        @runners.each do |runner|
          @thread_pool.post { run_child_then_cascade(runner) }
          posted += 1
        end
      rescue Concurrent::RejectedExecutionError
        raise unless stopping? # a stop shut the pool as the run began, its children already stopped

        (@runners.length - posted).times { @children_returned.count_down }
      end

      # A child's run, then the cascade it starts. The child counts as returned
      # once its error is recorded, before the cascade, which may hang in a
      # sibling's hook; an error escaping the cascade kills the rest.
      def run_child_then_cascade(runner)
        error = run_child(runner)
        error ? cascade_after_failure(error) : cascade_after_return(runner)
      rescue Exception => e # rubocop:disable Lint/RescueException
        exit_immediately!(reason: reason_for(e)) if pulls_fire_alarm?(e)
        record_child_failure(runner, e)
        kill_children(reason: ending_reason)
      end

      # Returns the error the child's run ended on, recorded, or nil.
      def run_child(runner)
        runner.run!
        nil
      rescue Busybee::Worker::Shutdown, *RECOVERABLE_ERRORS => e
        record_child_failure(runner, e)
        e
      rescue Exception => e # rubocop:disable Lint/RescueException
        exit_immediately!(reason: reason_for(e))
        record_child_failure(runner, e)
        e # the cascade then kills the siblings, under the first fire's reason
      ensure
        @children_returned.count_down
      end

      # Whichever child claims its own stop closes the others' intake on the
      # spot, firing nothing; each keeps its in-flight perform and waits for the
      # cascade's reason.
      def close_intake_beside(claimer)
        @runners.each { |runner| runner.close_intake! unless runner.equal?(claimer) }
      end

      # The latest child deadline's remainder; a child refused before it ran has none.
      def children_seconds_left
        @runners.filter_map { |runner| runner.teardown_clock.remaining }.max || shutdown_wait_seconds
      end

      # A child that stopped takes the rest with it, under its reason, or kills
      # them if the process must exit immediately: a job type nobody works is a
      # silent outage.
      def cascade_after_return(runner)
        return kill_children(reason: ending_reason) if exit_immediately?

        reason = runner.stop_reason # the reason itself: stopping? also counts the alarm
        stop!(reason: reason) if reason
      end

      # A child's recoverable error stops the rest gracefully, the container adopting
      # its reason (:crash/:gateway_error/:unhealthy), unless the process must exit
      # immediately: then the fire decides, as for any other child ending.
      def cascade_after_failure(error)
        return kill_children(reason: ending_reason) if exit_immediately?

        stop!(reason: reason_for(error))
      end

      # Record before cascading, always: a cascade can end this very thread, and
      # an unrecorded error would leave Multi#run! with nothing to re-raise,
      # reporting a clean shutdown for a container that crashed.
      def record_child_failure(runner, error)
        @thread_error.update { |prev| prev || error }
        name = runner_worker_name(runner)
        Logging.error("Stopping all workers after #{name} failed", error: error)
      end

      # Not #kill!: its @thread_pool.kill would end this very pool thread
      # mid-statement, leaving the pool unterminated and hanging the
      # wait_for_termination Multi#run! sits in. Killing the children lets each
      # run! return on its own. The reason stays the crash's: nobody forced this.
      def kill_children(reason:)
        @stop_reason.compare_and_set(nil, reason)
        @runners.each { |runner| runner.kill!(reason: reason) }
        @thread_pool.shutdown
      end

      def runner_worker_name(runner)
        runner.worker_class.name || "(anonymous worker)"
      end

      def check_connection_pool_size(worker_classes)
        return unless defined?(ActiveRecord::Base)

        pool_size = ActiveRecord::Base.connection_pool.size
        worker_count = worker_classes.length

        if pool_size < worker_count
          Logging.error("Process #{Process.pid} is running #{worker_count} workers but the database " \
                        "connection pool size is only #{pool_size}. This may cause connection timeout " \
                        "errors. Adjust the pool size (usually via RAILS_MAX_THREADS) or reduce the " \
                        "number of workers in this process.")
        else
          Logging.info("Running #{worker_count} workers in process #{Process.pid} with a database " \
                       "connection pool of #{pool_size}")
        end
      end
    end
  end
end
