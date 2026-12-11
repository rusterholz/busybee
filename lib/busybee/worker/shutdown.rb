# frozen_string_literal: true

module Busybee
  class Worker
    # The worker process should shut down: raised by `shutdown_on`, or by
    # usercode declaring unhealth itself. `cause` carries the original, if any.
    # Outside StandardError, so an ordinary `rescue` lets it through to the
    # runner; it never pulls the fire alarm (Runner::ExitImmediately).
    class Shutdown < Exception # rubocop:disable Lint/InheritException
      attr_reader :worker_class

      # worker_class is optional so `raise Shutdown, "msg"` can be written at all.
      def initialize(message = "Shutting down worker #{Busybee.worker_name}", worker_class: nil)
        @worker_class = worker_class
        super(message)
      end

      # Conditional: naming an absent cause gives "replica lag too high due to error".
      def message
        super.dup.tap do |msg|
          msg << " due to #{cause.class.name || 'error'}" if cause
          msg << " in #{worker_class.name}" if worker_class&.name
          msg << ": \"#{cause.message}\"" if cause
        end
      end

      # The triggering error: a Shutdown's cause (or itself, uncaused); anything
      # else passes through. The one unwrap exit classification and autofail read.
      def self.unwrap(exception)
        return exception unless exception.is_a?(self)

        exception.cause || exception
      end

      # The shutdown_on classification, shared by the perform and hook rescues;
      # matches down the cause chain, as Rescuable does, to see inside a library's
      # wrapper. A nil or configuration-less worker_class leaves the gem-level list.
      def self.triggered_by?(error, worker_class)
        per_worker = worker_class.respond_to?(:configuration) ? worker_class.configuration.shutdown_on : []
        listed = per_worker + Busybee.shutdown_on_errors
        cause_chain(error).any? { |link| listed.any? { |klass| link.is_a?(klass) } }
      end

      # error, its cause, that one's, and so on, each once, so a cycle ends.
      def self.cause_chain(error)
        chain = []
        until error.nil? || chain.any? { |seen| seen.equal?(error) } # Exception#== compares by value
          chain << error
          error = error.is_a?(self) ? nil : error.cause # a hook raising as a Shutdown unwinds isn't its trigger
        end
        chain
      end
      private_class_method :cause_chain
    end
  end
end
