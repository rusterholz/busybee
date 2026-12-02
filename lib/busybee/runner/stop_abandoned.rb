# frozen_string_literal: true

module Busybee
  class Runner
    # The busybee command giving up on a stop past its deadline: raised into the
    # thread running the command, it unwinds without running more of the stop
    # and without pulling the fire alarm, and the command's entry point exits
    # with its status. Outside StandardError, so an ordinary `rescue` lets it pass.
    class StopAbandoned < Exception # rubocop:disable Lint/InheritException
      attr_reader :status

      def initialize(status)
        @status = status
        super("Abandoned the stop, exiting with status #{status}")
      end
    end
  end
end
