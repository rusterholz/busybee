# frozen_string_literal: true

require "concurrent"

require "busybee/runner"
require "busybee/runner/app_boundary"

# Where a runner enters the host app's boundary: each moment's user code runs in
# a boundary of its own, under its source, and a job's whole unit of work shares one.
RSpec.describe "the host app's boundary around a runner's user code" do # rubocop:disable RSpec/DescribeClass
  around do |example|
    original = Busybee::Runner::AppBoundary.wrapper
    Busybee::Runner::AppBoundary.wrapper = recording_host
    isolate_busybee_hooks { example.run }
  ensure
    Busybee::Runner::AppBoundary.wrapper = original
  end

  # Each entry gets an id; a thread's open entries stack, innermost last.
  let(:entry_ids) { Concurrent::AtomicFixnum.new(0) }
  let(:recording_host) do
    ids = entry_ids
    lambda do |source, &block|
      stack = (Thread.current[:spec_app_boundary] ||= [])
      stack.push([source, ids.increment])
      block.call
    ensure
      stack.pop
    end
  end

  let(:seen) { Concurrent::Array.new }

  # The moment, the boundaries it ran inside, and its thread.
  def record(moment) = seen << [moment, (Thread.current[:spec_app_boundary] || []).dup, Thread.current]
  def entries_of(moment) = seen.select { |m, _, _| m == moment }.map { |_, stack, _| stack }

  def only_entry(moment)
    entries = entries_of(moment)
    raise "#{moment} fired #{entries.size} times" unless entries.one?

    entries.first
  end

  def record_every_moment
    %i[on_worker_started on_worker_stop_requested on_worker_stopping on_worker_shutdown].each do |moment|
      Busybee.public_send(moment) { |_status| record(moment) }
    end
    %i[on_job_activated on_job_executed on_job_not_executed].each do |moment|
      Busybee.public_send(moment) { |_job| record(moment) }
    end
    Busybee.around_job_execution do |_job, execute|
      record(:around_job_execution)
      execute.call
    end
  end

  def worker_class(&perform)
    spec = self
    perform ||= proc { spec.record(:perform) && {} }
    Class.new(Busybee::Worker) do
      job_type "app_boundary"
      define_method(:perform, &perform)
    end
  end

  describe "a job run by a worker" do
    before do
      record_every_moment
      execute_worker(worker_class)
    end

    it "runs each worker moment in a worker boundary of its own" do
      %i[on_worker_started on_worker_stop_requested on_worker_stopping on_worker_shutdown].each do |moment|
        expect(entries_of(moment)).to match([[["worker.busybee", Integer]]]), moment.to_s
      end
    end

    it "runs on_job_activated in a job boundary of its own" do
      activated = only_entry(:on_job_activated)
      performed = only_entry(:perform)

      expect(activated).to match([["job.busybee", Integer]])
      expect(activated).not_to eq(performed)
    end

    it "runs around_job_execution, perform and on_job_executed in one job boundary" do
      unit_of_work = only_entry(:around_job_execution)

      expect(unit_of_work).to match([["job.busybee", Integer]])
      expect([only_entry(:perform), only_entry(:on_job_executed)]).to eq([unit_of_work, unit_of_work])
    end
  end

  it "runs on_job_not_executed in a job boundary of its own" do
    record_every_moment
    worker = start_test_worker(worker_class { worker.stop! && {} })
    jobs = Array.new(2) { |i| build_test_job(type: "app_boundary", client: worker.client, key: 10 + i) }
    worker.activate(jobs)

    expect(entries_of(:on_job_not_executed)).to match([[["job.busybee", Integer]]])
  end

  describe "a streamed job" do
    subject(:runner) { Busybee::Runner::Streaming.new(klass, runtime_config: runtime_config, client: client) }

    let(:klass) { worker_class.tap { |k| k.streaming(buffer: true) } }
    let(:runtime_config) { Busybee::RuntimeConfig.new.resolve_for(klass) }
    let(:client) { instance_double(Busybee::Client) }
    let(:stream) { instance_double(Busybee::JobStream) }
    let(:stream_gate) { Concurrent::Event.new }

    it "runs on_job_activated in a job boundary on the pump thread, apart from its execution" do
      record_every_moment
      allow(stream).to receive(:close) { stream_gate.set }
      allow(client).to receive(:open_job_stream) do
        allow(stream).to receive(:each) do |&block|
          block.call(build_test_job(type: "app_boundary", key: 42))
          stream_gate.wait
        end
        stream
      end
      Busybee.on_job_executed { |_job| runner.stop! }

      runner.run!

      activated = seen.find { |m, _, _| m == :on_job_activated }
      expect(activated[1]).to match([["job.busybee", Integer]])
      expect(activated[2]).not_to be(Thread.current)
      expect(only_entry(:perform)).to match([["job.busybee", Integer]])
    end
  end
end
