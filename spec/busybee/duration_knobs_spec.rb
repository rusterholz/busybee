# frozen_string_literal: true

require "busybee"
require "busybee/durations"
require "busybee/worker"

# Finds every duration knob by what it refuses, so a knob added later can't miss its floor.
RSpec.describe "every duration knob's floor" do # rubocop:disable RSpec/DescribeClass
  around do |example|
    saved = Busybee.instance_variables.to_h { |ivar| [ivar, Busybee.instance_variable_get(ivar)] }
    example.run
  ensure
    (Busybee.instance_variables - saved.keys).each { |ivar| Busybee.remove_instance_variable(ivar) }
    saved.each { |ivar, value| Busybee.instance_variable_set(ivar, value) }
  end

  before { allow(Busybee::Logging).to receive(:warn) }

  def not_a_duration = "not a duration"

  # The knob a value was refused for as not a duration, or nil.
  def refused_name
    yield
    nil
  rescue ArgumentError, Busybee::InvalidWorkerDefinition => e
    e.message[/\A`?(\w+)`? accepts a number, ActiveSupport::Duration, or numeric String/, 1]&.to_sym
  end

  let(:configuration) { Busybee::Worker::Configuration.new(Class.new(Busybee::Worker)) }

  let(:setter_knobs) do
    Busybee.singleton_class.public_instance_methods.grep(/\A[a-z]\w*=\z/).filter_map do |setter|
      refused_name { Busybee.public_send(setter, not_a_duration) }
    end
  end

  let(:dsl_knobs) do
    setters = Busybee::Worker::Configuration.public_instance_methods.grep(/\A[a-z]\w*=\z/) -
              %i[polling_config= streaming_config=] # keyword settings, probed key by key below
    plain = setters.map { |setter| refused_name { configuration.public_send(setter, not_a_duration) } }
    polling = Busybee::Worker::Configuration::VALID_POLLING_KWARGS.map do |knob|
      refused_name { configuration.polling_config = { knob => not_a_duration } }
    end
    streaming = Busybee::Worker::Configuration::VALID_STREAMING_KWARGS.map do |knob|
      refused_name { configuration.streaming_config = { knob => not_a_duration } }
    end
    (plain + polling + streaming).compact
  end

  it "finds the knobs it looks for" do
    expect(setter_knobs).to include(:default_job_timeout, :grpc_keepalive_interval, :default_buffer_throttle)
    expect(dsl_knobs).to include(:job_timeout, :request_timeout, :buffer_throttle)
  end

  it "lists every Busybee.* and worker DSL duration in Durations::FLOORS" do
    expect((setter_knobs + dsl_knobs).uniq - Busybee::Durations::FLOORS.keys).to be_empty
  end
end
