# frozen_string_literal: true

require "json"
require "rspec/core"

# The adopter-suite harness's formatter: writes one JSON object mapping each
# example's full description to "passed", "pending", or its failure's message
# (through JSON.generate, clear of ActiveSupport's to_json).
class AdopterSuiteResults
  RSpec::Core::Formatters.register self, :example_finished, :close

  def initialize(output)
    @output = output
    @results = {}
  end

  def example_finished(notification)
    example = notification.example
    @results[example.full_description] = example.exception&.message || example.execution_result.status.to_s
  end

  def close(_notification) = @output.write(JSON.generate(@results))
end
