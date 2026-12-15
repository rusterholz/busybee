# frozen_string_literal: true

require "concurrent"

# A call a worker hook makes is attributed to the worker, at all four moments,
# through a real client: each moment's call carries that moment's own status.
RSpec.describe "calls from worker hooks", :gateway do # rubocop:disable RSpec/DescribeClass
  let(:moments) { %i[on_worker_started on_worker_stop_requested on_worker_stopping on_worker_shutdown] }
  let(:runtime_config) { Busybee::RuntimeConfig.new.resolve_for(worker_class) }
  let(:fired) { Concurrent::Hash.new }
  let(:calls) { Concurrent::Hash.new }

  around { |example| isolate_busybee_hooks { example.run } }

  before do
    gateway.on(:publish_message) { Busybee::GRPC::PublishMessageResponse.new }
    client = gateway.client
    moments.each do |type|
      Busybee.public_send(type) do |status|
        fired[type] = [status, Thread.current]
        client.publish_message(type.to_s, correlation_key: "worker")
      end
    end
    Busybee.after_call(rpc: :publish_message) { |call| calls[call.request.name.to_sym] = call }
  end

  def worker(mode)
    Class.new(Busybee::Worker) do
      job_type "worker_moment_calls"
      worker_mode mode

      def perform = {}
    end
  end

  shared_examples "a worker's own calls" do |worker_mode|
    it "attributes each moment's call to the status that moment's hooks received", :aggregate_failures do
      moments.each do |type|
        expect(calls[type]&.worker_status).to equal(fired.fetch(type).first), "#{type}'s call"
      end
    end

    it "labels each moment's call with the worker", :aggregate_failures do
      moments.each do |type|
        expect(calls.fetch(type).context_tags).to include(job_type: "worker_moment_calls", worker_mode: worker_mode),
                                                  "#{type}'s call"
      end
    end

    it "puts every moment's call on the wire" do
      expect(gateway.received(:publish_message).map(&:name)).to eq(moments.map(&:to_s))
    end
  end

  describe "on a polling worker" do
    let(:worker_class) { worker(:polling) }
    let(:runner) { Busybee::Runner::Polling.new(worker_class, runtime_config: runtime_config, client: gateway.client) }

    before do
      gateway.on(:activate_jobs) { [] }
      stopper = Thread.new do
        sleep 0.005 until gateway.received(:activate_jobs).any?
        runner.stop!(reason: :sigterm)
      end
      run_to_completion
      stopper.join(5)
    end

    it_behaves_like "a worker's own calls", :polling
  end

  # The gateway ends the stream, so on_worker_stop_requested fires on the stream
  # reader's thread rather than the one running the worker.
  describe "on a streaming worker whose stream the gateway closes" do
    let(:worker_class) { worker(:streaming) }
    let(:runner) { Busybee::Runner::Streaming.new(worker_class, runtime_config: runtime_config, client: gateway.client) }

    before do
      gateway.on(:stream_activated_jobs) { [] }
      run_to_completion
    end

    it_behaves_like "a worker's own calls", :streaming

    it "fires on_worker_stop_requested off the worker's own thread" do
      expect(fired.fetch(:on_worker_stop_requested).last).not_to equal(fired.fetch(:on_worker_started).last)
    end
  end
end
