# frozen_string_literal: true

require "busybee/error"

module Busybee
  class Worker
    # The checks of a job against the inputs and outputs a worker class
    # declares (DSL). Extended into Worker, beside DSL.
    module Contract
      # Validate that `result` includes every output declared `required: true`.
      # Used by both auto-complete (perform_job's success path) and the
      # instance #complete! method.
      #
      # @raise [Busybee::MissingOutput] if any required output is missing
      def validate_required_outputs!(result, config = configuration)
        missing = config.outputs.select(&:required).reject { |o| result.key?(o.name) || result.key?(o.name.to_s) }
        return if missing.empty?

        names = missing.map { |o| ":#{o.name}" }.join(", ")
        raise Busybee::MissingOutput, "Missing required outputs for #{config.job_type} worker: #{names}"
      end

      # Validate that `result` includes no keys beyond the declared outputs,
      # when `strict_outputs` is enabled. Used by both auto-complete and the
      # instance #complete! method.
      #
      # @raise [Busybee::UndeclaredOutput] if any undeclared output is present
      def validate_undeclared_outputs!(result, config = configuration)
        return unless config.strict_outputs?

        declared = config.outputs.flat_map { |o| [o.name, o.name.to_s] }
        undeclared = result.keys.reject { |k| declared.include?(k) }
        return if undeclared.empty?

        names = undeclared.map { |k| ":#{k}" }.join(", ")
        raise Busybee::UndeclaredOutput, "Undeclared outputs for #{config.job_type} worker: #{names}. " \
                                         "Declare with `output :name` or set `strict_outputs false`"
      end

      private

      # perform_job's input check, before the perform hooks run.
      #
      # @raise [Busybee::MissingInput] if a required input is absent from the job
      def validate_inputs!(instance, config)
        missing = config.inputs.select(&:required).reject { |input| input_present?(instance, input) }
        return if missing.empty?

        names = missing.map { |i| ":#{i.name}" }.join(", ")
        raise Busybee::MissingInput, "Missing required inputs for #{config.job_type} worker: #{names}"
      end

      def input_present?(instance, input)
        Array(input.source).any? { |src| !instance.public_send(:"#{src}s")[input.name.to_s].nil? }
      end
    end
  end
end
