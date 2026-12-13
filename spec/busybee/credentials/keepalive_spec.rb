# frozen_string_literal: true

require "concurrent"

require "busybee/client"
require "busybee/credentials/insecure"

# Keepalive end to end: a real channel to the fault-injection gateway, through a
# proxy that freezes the way a suspended host does. The guard bounds a regression
# to seconds instead of grpc's 60 s ping-ack default.
RSpec.describe "keepalive against a frozen gateway", :gateway do # rubocop:disable RSpec/DescribeClass
  let(:interval) { 1.0 }
  let(:timeout) { 1.0 }
  let(:guard) { 10 }
  let(:detection_window) { timeout..(interval + timeout + 1.5) }

  let(:proxy) { FrozenPeerProxy.new(gateway.address).start }
  let(:client) { Busybee::Client.new(Busybee::Credentials::Insecure.new(cluster_address: proxy.address)) }
  let(:entered) { Concurrent::Event.new }
  let(:release) { Concurrent::Event.new }

  around do |example|
    saved = %i[@grpc_keepalive_interval @grpc_keepalive_timeout].map { |ivar| Busybee.instance_variable_get(ivar) }
    Busybee.grpc_keepalive_interval = interval * 1000
    Busybee.grpc_keepalive_timeout = timeout * 1000
    example.run
  ensure
    Busybee.grpc_keepalive_interval, Busybee.grpc_keepalive_timeout = saved
  end

  after do
    release.set
    proxy.stop
  end

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  # The call, blocked in the gateway, on a thread of its own; its error once it ends.
  def call_in_background(&call)
    Thread.new do
      call.call
      nil
    rescue StandardError => e
      e
    end
  end

  # [error, seconds from freeze to failure], once the gateway holds the call.
  def failure_after_freeze(idle_before_freeze: 0, &)
    caller_thread = call_in_background(&)
    expect(entered.wait(5)).to be(true), "the gateway never received the call"
    sleep(idle_before_freeze) # the idle stretch is the scenario, not a wait for an event
    seconds_until_ended(caller_thread) { proxy.freeze! }
  ensure
    caller_thread&.kill
  end

  def seconds_until_ended(caller_thread)
    yield
    started = now
    expect(caller_thread.join(guard)).to be_truthy, "call still blocked #{guard}s after the peer froze"
    [caller_thread.value, now - started]
  end

  def hold_until_released
    entered.set
    release.wait(guard * 3)
  end

  matcher :be_a_detected_freeze do |elapsed, window|
    match { |error| error.is_a?(Busybee::GRPC::Error) && error.grpc_status == :unavailable && window.cover?(elapsed) }
    failure_message { |error| "expected UNAVAILABLE in #{window}s; got #{error.inspect} after #{elapsed.round(2)}s" }
  end

  context "with a job stream open" do
    before do
      gateway.on(:stream_activated_jobs) { Enumerator.new { |_| hold_until_released } }
    end

    it "fails the stream about one interval plus one timeout after the peer freezes" do
      error, elapsed = failure_after_freeze { client.open_job_stream("frozen").each { nil } }

      expect(error).to be_a_detected_freeze(elapsed, detection_window)
    end

    it "still detects the freeze after the stream has idled through several pings" do
      error, elapsed = failure_after_freeze(idle_before_freeze: interval * 3.5) do
        client.open_job_stream("frozen").each { nil }
      end

      expect(error).to be_a_detected_freeze(elapsed, detection_window)
    end
  end

  context "with a unary call in flight" do
    before do
      gateway.on(:publish_message) do
        hold_until_released
        Busybee::GRPC::PublishMessageResponse.new
      end
    end

    it "fails the call about one interval plus one timeout after the peer freezes" do
      error, elapsed = failure_after_freeze { client.publish_message("frozen", correlation_key: "k") }

      expect(error).to be_a_detected_freeze(elapsed, detection_window)
    end
  end
end
