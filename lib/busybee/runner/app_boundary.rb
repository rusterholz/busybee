# frozen_string_literal: true

require "busybee/runner/exit_immediately"
require "busybee/worker/shutdown"

module Busybee
  class Runner
    # The host app's boundary around each piece of user code busybee runs on its
    # own threads: a job's unit of work, each job-hook firing, each worker moment.
    # Each starts isolated from the last: with Rails, whose Railtie sets the
    # wrapper to the app's executor, each job starts with fresh Current
    # attributes and the query cache on. With no host app, it just yields.
    module AppBoundary
      extend ExitImmediately

      private_class_method(*ExitImmediately.instance_methods - [:exit_immediately?])

      PASS_THROUGH = ->(_source, &block) { block.call }

      @wrapper = PASS_THROUGH

      class << self
        # Called as wrapper.call(source) { ... }; set once, at boot.
        attr_accessor :wrapper

        # A Shutdown is a verdict, not an error for the host to report: it leaves
        # the wrapper as a return, then raises again here, the same object.
        def around(source)
          return yield if exit_immediately? # the process may be out of memory

          stopped = nil
          result = wrapper.call(source) do
            yield
          rescue Busybee::Worker::Shutdown => e
            stopped = e
          end
          raise stopped if stopped

          result
        end
      end
    end
  end
end
