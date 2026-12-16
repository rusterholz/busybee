# frozen_string_literal: true

require "active_support/core_ext/numeric/time"
require "concurrent"

RSpec.describe Busybee::Runner::Streaming do
  subject(:runner) { described_class.new(worker_class, runtime_config: runtime_config, client: client) }

  let(:client) { instance_double(Busybee::Client) }
  let(:job) { build_test_job(key: 1, retries: 3) }
  let(:stream) { instance_double(Busybee::JobStream) }
  let(:runtime_config) { Busybee::RuntimeConfig.new.resolve_for(worker_class) }

  let(:worker_class) do
    Class.new(Busybee::Worker) do
      job_type "test_worker"
      streaming buffer: false

      def perform
        # no-op
      end
    end
  end

  before do
    allow(stream).to receive(:close)
  end

  describe "#initialize" do
    it "stores the worker class" do
      expect(runner.instance_variable_get(:@worker_class)).to be(worker_class)
    end

    it "inherits Runner interface" do
      expect(runner).to be_a(Busybee::Runner)
      expect(runner.stopping?).to be false
      expect(runner.running?).to be false
    end
  end

  describe "#run!" do
    around { |example| isolate_busybee_hooks { example.run } }

    def closes_then_stops
      Concurrent::Array.new.tap do |order|
        allow(stream).to receive(:close) { order << :close }
        Busybee.on_worker_stopping { |_status| order << :stopping }
      end
    end

    it "opens a job stream with resolved options" do
      allow(client).to receive(:open_job_stream) do |type, **opts|
        expect(type).to eq("test_worker")
        expect(opts).to include(:job_timeout)
        allow(stream).to receive(:each)
        stream
      end

      runner.run!

      expect(client).to have_received(:open_job_stream)
    end

    it "does not open a stream if already stopping" do
      allow(client).to receive(:open_job_stream)

      runner.stop!
      runner.run!

      expect(client).not_to have_received(:open_job_stream)
    end

    it "seeds a worker into ambient context around opening the stream, so the open Call folds it" do
      seen = :unset
      allow(client).to receive(:open_job_stream) do
        seen = Busybee::Client::Call.current_worker_status
        allow(stream).to receive(:each)
        stream
      end

      runner.run!

      aggregate_failures do
        expect(seen).to be_a(Busybee::Worker::Status)
        expect(seen.worker_class).to be(worker_class)
      end
    end

    it "processes jobs via worker_class.perform_job" do
      allow(client).to receive(:open_job_stream) do
        allow(stream).to receive(:each).and_yield(job)
        stream
      end
      allow(worker_class).to receive(:perform_job) do
        runner.stop!
      end

      runner.run!

      expect(worker_class).to have_received(:perform_job).with(job)
    end

    it "sets running? to true during execution and false after" do
      allow(client).to receive(:open_job_stream) do
        allow(stream).to receive(:each) do
          expect(runner.running?).to be true
        end
        stream
      end

      runner.run!

      expect(runner.running?).to be false
    end

    it "sets running? to false even when an error is raised" do
      allow(client).to receive(:open_job_stream).and_raise(RuntimeError, "boom")

      expect { runner.run! }.to raise_error(RuntimeError, "boom")
      expect(runner.running?).to be false
    end

    it "passes job_type from worker configuration" do
      allow(client).to receive(:open_job_stream) do |type, **_opts|
        expect(type).to eq("test_worker")
        allow(stream).to receive(:each)
        stream
      end

      runner.run!
    end

    it "passes worker DSL job_timeout override in streaming options" do
      worker_class.job_timeout 120_000

      allow(client).to receive(:open_job_stream) do |_type, **opts|
        expect(opts[:job_timeout]).to eq(120_000)
        allow(stream).to receive(:each)
        stream
      end

      runner.run!
    end

    it "passes gem default job_timeout when worker has no override" do
      allow(client).to receive(:open_job_stream) do |_type, **opts|
        expect(opts[:job_timeout]).to eq(Busybee.default_job_timeout)
        allow(stream).to receive(:each)
        stream
      end

      runner.run!
    end

    it "closes the stream before the worker starts stopping, on a normal exit" do
      order = closes_then_stops
      allow(client).to receive(:open_job_stream) do
        allow(stream).to receive(:each)
        stream
      end

      runner.run!

      expect(order.uniq).to eq(%i[close stopping])
    end

    it "closes the stream before the worker starts stopping, on error" do
      order = closes_then_stops
      allow(client).to receive(:open_job_stream) do
        allow(stream).to receive(:each).and_raise(RuntimeError, "stream broke")
        stream
      end

      expect { runner.run! }.to raise_error(RuntimeError, "stream broke")
      expect(order.uniq).to eq(%i[close stopping])
    end

    context "when worker raises Busybee::Worker::Shutdown" do
      let(:shutdown_error) { Busybee::Worker::Shutdown.new("shutting down", worker_class: worker_class) }

      around { |example| isolate_busybee_hooks { example.run } }

      it "tags the stop :unhealthy (the worker declared itself down)" do
        captured = nil
        Busybee.on_worker_shutdown { |worker| captured = worker }
        allow(client).to receive(:open_job_stream) do
          allow(stream).to receive(:each).and_yield(job)
          stream
        end
        allow(worker_class).to receive(:perform_job).and_raise(shutdown_error)

        expect { runner.run! }.to raise_error(Busybee::Worker::Shutdown)
        expect(captured.reason).to eq(:unhealthy)
      end

      it "stores the error, stops, and re-raises after clean exit" do
        allow(client).to receive(:open_job_stream) do
          allow(stream).to receive(:each).and_yield(job)
          stream
        end
        allow(worker_class).to receive(:perform_job).and_raise(shutdown_error)

        expect { runner.run! }.to raise_error(Busybee::Worker::Shutdown)
        expect(runner.stopping?).to be true
        expect(runner.running?).to be false
      end

      it "does not process more jobs after Shutdown" do
        jobs = [
          build_test_job(key: 1, retries: 3),
          build_test_job(key: 2, retries: 5)
        ]
        allow(jobs[1]).to receive(:fail!)

        allow(client).to receive(:open_job_stream) do
          allow(stream).to receive(:each).and_yield(jobs[0]).and_yield(jobs[1])
          stream
        end
        allow(worker_class).to receive(:perform_job).and_raise(shutdown_error)

        expect { runner.run! }.to raise_error(Busybee::Worker::Shutdown)
        expect(worker_class).to have_received(:perform_job).once
      end
    end

    context "when stream ends without stop!" do
      it "exits cleanly" do
        allow(client).to receive(:open_job_stream) do
          allow(stream).to receive(:each) # yields nothing, returns immediately
          stream
        end

        runner.run!

        expect(runner.running?).to be false
      end
    end

    context "when graceful shutdown is triggered" do
      it "hands remaining yielded jobs back with preserved retries, unworked" do # rubocop:disable RSpec/ExampleLength
        jobs = [
          build_test_job(key: 1, retries: 3),
          build_test_job(key: 2, retries: 5)
        ]
        allow(client).to receive(:fail_job)

        allow(client).to receive(:open_job_stream) do
          allow(stream).to receive(:each) do |&block|
            block.call(jobs[0])
            runner.stop!
            block.call(jobs[1])
          end
          stream
        end
        allow(worker_class).to receive(:perform_job)

        runner.run!

        aggregate_failures do
          expect(worker_class).to have_received(:perform_job).with(jobs[0]).once
          expect(worker_class).not_to have_received(:perform_job).with(jobs[1])
          expect(client).to have_received(:fail_job).with(
            2, "Worker shutting down", retries: 5, backoff: Busybee.default_fail_job_backoff
          )
          expect(jobs[1].status).to eq(:ready)
        end
      end

      it "uses the worker's configured backoff during shutdown" do
        worker_class.fail_job_backoff 30_000
        job_to_hand_back = build_test_job(key: 1, retries: 3)
        allow(client).to receive(:fail_job)

        allow(client).to receive(:open_job_stream) do
          allow(stream).to receive(:each) do |&block|
            runner.stop!
            block.call(job_to_hand_back)
          end
          stream
        end

        runner.run!

        expect(client).to have_received(:fail_job).with(
          1, "Worker shutting down", retries: 3, backoff: 30_000
        )
      end

      it "logs a warning when handing a shutdown job back raises an error" do
        bad_job = build_test_job(key: 99, retries: 1)
        allow(client).to receive(:fail_job).and_raise(StandardError, "grpc gone")

        allow(client).to receive(:open_job_stream) do
          allow(stream).to receive(:each) do |&block|
            runner.stop!
            block.call(bad_job)
          end
          stream
        end

        lines = capture_busybee_log { runner.run! }

        expect(lines).to include("WARN [busybee] Failed to hand test job #99 back during shutdown " \
                                 "(StandardError: grpc gone)")
      end
    end
  end

  describe "#stop!" do
    it "closes the stream to unblock iteration" do
      allow(client).to receive(:open_job_stream) do
        allow(stream).to receive(:each) do
          runner.stop!
        end
        stream
      end

      runner.run!

      # close called by stop! + ensure
      expect(stream).to have_received(:close).at_least(:twice)
    end

    it "is safe to call before stream is opened" do
      expect { runner.stop! }.not_to raise_error
    end
  end

  context "with buffered mode (default)" do
    subject(:runner) { described_class.new(queue_worker_class, runtime_config: runtime_config, client: client) }

    let(:runtime_config) { Busybee::RuntimeConfig.new.resolve_for(queue_worker_class) }
    let(:queue_worker_class) do
      Class.new(Busybee::Worker) do
        job_type "test_worker"

        def perform
          # no-op
        end
      end
    end

    # Simulate a long-lived gRPC stream: each blocks until close is called.
    # Without this, mock streams that return immediately trigger pump shutdown,
    # racing with the main thread's processing.
    let(:stream_gate) { Concurrent::Event.new }

    before do
      allow(stream).to receive(:close) { stream_gate.set }
    end

    describe "#initialize" do
      it "creates a thread-safe job buffer" do
        expect(runner.instance_variable_get(:@job_buffer)).to be_a(Queue)
      end
    end

    describe "#run!" do
      around { |example| isolate_busybee_hooks { example.run } }

      it "processes jobs pumped from stream through the buffer" do
        streamed_job = build_test_job(key: 42, retries: 1)

        allow(client).to receive(:open_job_stream) do
          allow(stream).to receive(:each) do |&block|
            block.call(streamed_job)
            stream_gate.wait # stay open like a real gRPC stream
          end
          stream
        end
        allow(queue_worker_class).to receive(:perform_job) { runner.stop! }

        runner.run!

        expect(queue_worker_class).to have_received(:perform_job).with(streamed_job)
      end

      it "blocks on buffer until a job arrives" do
        allow(client).to receive(:open_job_stream) do
          allow(stream).to receive(:each) { stream_gate.wait }
          stream
        end
        allow(queue_worker_class).to receive(:perform_job) { runner.stop! }

        # Push a job after a short delay: run! must block until this arrives
        Thread.new do
          sleep 0.05
          runner.instance_variable_get(:@job_buffer).push(job)
        end

        runner.run!

        expect(queue_worker_class).to have_received(:perform_job).with(job)
      end

      it "re-raises pump thread stream errors from run!" do
        stream_error = Busybee::GRPC::Error.new("Job stream failed")

        allow(client).to receive(:open_job_stream) do
          allow(stream).to receive(:each).and_raise(stream_error)
          stream
        end

        expect { runner.run! }.to raise_error(Busybee::GRPC::Error, "Job stream failed")
        expect(runner.stopping?).to be true
        expect(runner.running?).to be false
      end

      it "reports an unrecovered pump stream error as :gateway_error, not a fabricated :signal" do
        stream_error = Busybee::GRPC::Error.new("Job stream failed")
        captured = nil
        Busybee.on_worker_shutdown { |worker| captured = worker }
        allow(client).to receive(:open_job_stream) do
          allow(stream).to receive(:each).and_raise(stream_error)
          stream
        end

        expect { runner.run! }.to raise_error(Busybee::GRPC::Error)
        expect(captured.reason).to eq(:gateway_error)
      end

      it "reports :gateway_closed when the stream closes cleanly on its own (pump backstop)" do
        captured = nil
        Busybee.on_worker_shutdown { |worker| captured = worker }
        allow(client).to receive(:open_job_stream) do
          allow(stream).to receive(:each) # yields nothing, returns at once = clean server-side close
          stream
        end

        thread = Thread.new { runner.run! }
        joined = thread.join(3)

        aggregate_failures do
          expect(joined).not_to be_nil, "runner.run! hung: pump ensure did not unblock the main thread"
          expect(runner.running?).to be false
          expect(captured.reason).to eq(:gateway_closed)
        end
      end

      it "joins pump thread and drains remaining buffer during shutdown" do # rubocop:disable RSpec/ExampleLength
        leftover = build_test_job(key: 88, retries: 2)
        allow(client).to receive(:fail_job)

        allow(client).to receive(:open_job_stream) do
          allow(stream).to receive(:each) { stream_gate.wait }
          stream
        end

        # Push a job then stop: the job should be failed during ensure cleanup
        Thread.new do
          sleep 0.05
          runner.instance_variable_get(:@job_buffer).push(leftover)
          runner.stop!
        end

        runner.run!

        aggregate_failures do
          expect(client).to have_received(:fail_job).with(
            88, "Worker shutting down", retries: 2, backoff: Busybee.default_fail_job_backoff
          )
          expect(leftover.status).to eq(:ready)
        end
      end

      # The stop lands between the consumer's pop and its stopping? check, which
      # only another thread can do in production. A buffer that stops the runner
      # as it hands a job out puts the stop there deterministically.
      def stop_on_pop(runner)
        buffer = Class.new(Queue) do
          attr_accessor :runner

          def pop(...) = super.tap { |item| runner.stop! unless item == :stop }
        end.new
        buffer.runner = runner
        runner.instance_variable_set(:@job_buffer, buffer)
      end

      it "hands back a job it took from the buffer just as the stop arrived" do
        allow(client).to receive(:fail_job)
        allow(queue_worker_class).to receive(:perform_job)
        stop_on_pop(runner)
        in_hand = build_test_job(key: 77, retries: 2)
        runner.send(:buffer_job, in_hand)

        runner.send(:process_buffered_jobs, wait_until: 0) # long past: work what is buffered, then return

        aggregate_failures do
          expect(queue_worker_class).not_to have_received(:perform_job)
          expect(client).to have_received(:fail_job).with(77, "Worker shutting down", retries: 2, backoff: anything)
          expect(in_hand.status).to eq(:ready)
        end
      end

      context "when stream ends without stop!" do
        it "exits cleanly (does not hang)" do
          allow(client).to receive(:open_job_stream) do
            allow(stream).to receive(:each) # yields nothing, returns immediately
            stream
          end

          thread = Thread.new { runner.run! }
          joined = thread.join(3)

          expect(joined).not_to be_nil, "runner.run! hung: pump thread did not unblock main thread"
          expect(runner.running?).to be false
          expect(runner.stopping?).to be true
        end
      end

      context "when worker raises Busybee::Worker::Shutdown" do
        let(:shutdown_error) { Busybee::Worker::Shutdown.new("shutting down", worker_class: queue_worker_class) }

        around { |example| isolate_busybee_hooks { example.run } }

        it "tags the stop :unhealthy (the worker declared itself down)" do
          captured = nil
          Busybee.on_worker_shutdown { |worker| captured = worker }
          allow(client).to receive(:open_job_stream) do
            allow(stream).to receive(:each) do |&block|
              block.call(job)
              stream_gate.wait
            end
            stream
          end
          allow(queue_worker_class).to receive(:perform_job).and_raise(shutdown_error)

          expect { runner.run! }.to raise_error(Busybee::Worker::Shutdown)
          expect(captured.reason).to eq(:unhealthy)
        end

        # The pump holds the job as @pump_job, already buffered, until the stop
        # closes the stream: the execution's handback and the drain both see it.
        it "hands back a job its around_job_execution stopped before perform, exactly once" do
          not_executed = []
          Busybee.around_job_execution { raise Busybee::Worker::Shutdown, "replica lag" }
          Busybee.on_job_not_executed { |handed_back| not_executed << handed_back.key }
          allow(client).to receive(:fail_job)
          allow(client).to receive(:open_job_stream) do
            allow(stream).to receive(:each) do |&block|
              block.call(job)
              stream_gate.wait
            end
            stream
          end

          expect { runner.run! }.to raise_error(Busybee::Worker::Shutdown)
          expect(client).to have_received(:fail_job).with(1, "Worker shutting down", retries: 3, backoff: anything).once
          expect([not_executed, runner.stop_reason]).to eq([[1], :unhealthy])
        end

        it "stores the error, stops, and re-raises after clean exit" do
          allow(client).to receive(:open_job_stream) do
            allow(stream).to receive(:each) do |&block|
              block.call(job)
              stream_gate.wait
            end
            stream
          end
          allow(queue_worker_class).to receive(:perform_job).and_raise(shutdown_error)

          expect { runner.run! }.to raise_error(Busybee::Worker::Shutdown)
          expect(runner.stopping?).to be true
          expect(runner.running?).to be false
        end
      end
    end

    describe "#stop!" do
      around { |example| isolate_busybee_hooks { example.run } }

      # A run accepted (start!, run!'s first step) and its stream open.
      before do
        runner.send(:start!)
        runner.instance_variable_set(:@stream, stream)
      end

      it "closes the stream and pushes :stop sentinel" do
        runner.stop!

        expect(stream).to have_received(:close)
        expect(runner.instance_variable_get(:@job_buffer).pop(true)).to eq(:stop)
      end

      it "closes the stream before firing on_worker_stop_requested (close-before-fire)" do
        order = []
        allow(stream).to receive(:close) { order << :close }
        Busybee.on_worker_stop_requested { order << :hook }

        runner.stop!

        expect(order).to eq(%i[close hook])
      end
    end

    describe "pump delay" do
      context "when buffer_throttle is set to a positive value" do
        subject(:runner) { described_class.new(throttled_worker_class, runtime_config: runtime_config, client: client) }

        let(:runtime_config) { Busybee::RuntimeConfig.new.resolve_for(throttled_worker_class) }
        let(:throttled_worker_class) do
          throttle = configured_throttle
          Class.new(Busybee::Worker) do
            job_type "test_worker"
            streaming buffer_throttle: throttle
            def perform; end
          end
        end
        let(:stream_gate) { Concurrent::Event.new }

        before do
          allow(stream).to receive(:close) { stream_gate.set }
        end

        # Milliseconds and a Duration are two spellings of one throttle, so they
        # have to reach sleep as the same number of seconds.
        {
          "integer milliseconds" => [5, 0.005],
          "a sub-second Duration" => [0.25.seconds, 0.25]
        }.each do |shape, (configured, expected_seconds)|
          context "when configured with #{shape}" do
            let(:configured_throttle) { configured }

            it "sleeps #{expected_seconds}s between stream reads" do # rubocop:disable RSpec/ExampleLength
              jobs = [
                build_test_job(key: 1, retries: 1),
                build_test_job(key: 2, retries: 1)
              ]

              allow(client).to receive(:open_job_stream) do
                allow(stream).to receive(:each) do |&block|
                  block.call(jobs[0])
                  block.call(jobs[1])
                  stream_gate.wait
                end
                stream
              end

              call_count = 0
              allow(throttled_worker_class).to receive(:perform_job) do
                call_count += 1
                runner.stop! if call_count >= 2
              end

              sleep_calls = []
              allow_any_instance_of(described_class).to receive(:sleep) do |_instance, duration| # rubocop:disable RSpec/AnyInstance
                sleep_calls << duration
              end

              runner.run!

              expect(sleep_calls.length).to be >= 1
              expect(sleep_calls).to all(eq(expected_seconds))
            end
          end
        end
      end

      context "when buffer_throttle is false (default, no throttling)" do
        # Uses the default queue_worker_class which has no buffer_throttle set

        it "does not sleep in the pump thread" do
          allow(client).to receive(:open_job_stream) do
            allow(stream).to receive(:each) do |&block|
              block.call(job)
              stream_gate.wait
            end
            stream
          end
          allow(queue_worker_class).to receive(:perform_job) { runner.stop! }

          allow_any_instance_of(described_class).to receive(:sleep) do |_instance, _duration| # rubocop:disable RSpec/AnyInstance
            raise "sleep should not be called when buffer_throttle is false"
          end

          runner.run!

          expect(queue_worker_class).to have_received(:perform_job).with(job)
        end
      end

      context "when buffer_throttle is 0 (minimal throttle)" do
        subject(:runner) do
          described_class.new(zero_delay_worker_class, runtime_config: runtime_config, client: client)
        end

        let(:runtime_config) { Busybee::RuntimeConfig.new.resolve_for(zero_delay_worker_class) }
        let(:zero_delay_worker_class) do
          Class.new(Busybee::Worker) do
            job_type "test_worker"
            streaming buffer_throttle: 0
            def perform; end
          end
        end
        let(:stream_gate) { Concurrent::Event.new }

        before do
          allow(stream).to receive(:close) { stream_gate.set }
        end

        it "calls sleep(0) between reads" do
          allow(client).to receive(:open_job_stream) do
            allow(stream).to receive(:each) do |&block|
              block.call(job)
              stream_gate.wait
            end
            stream
          end
          allow(zero_delay_worker_class).to receive(:perform_job) { runner.stop! }

          sleep_calls = []
          allow_any_instance_of(described_class).to receive(:sleep) do |_instance, duration| # rubocop:disable RSpec/AnyInstance
            sleep_calls << duration
          end

          runner.run!

          expect(sleep_calls).to include(0.0)
        end
      end
    end

    describe "#kill!" do
      it "terminates the pump thread" do
        pump = Thread.new { sleep 999 }
        runner.instance_variable_set(:@pump_thread, pump)
        runner.instance_variable_set(:@stream, stream)

        runner.kill!
        pump.join(1)

        expect(pump.alive?).to be false
        expect(runner.stopping?).to be true
      end

      it "flushes the buffer, dropping all pending jobs" do
        queue = runner.instance_variable_get(:@job_buffer)
        queue.push(build_test_job(key: 1))
        queue.push(build_test_job(key: 2))

        runner.kill!

        # Only :stop sentinel should remain
        expect(queue.pop(true)).to eq(:stop)
        expect { queue.pop(true) }.to raise_error(ThreadError) # empty
      end

      # A kill runs no job hooks (the container is stuck and adopter code is a
      # poor bet there), and on the real path (a second signal, then exit!) no
      # worker hook fires either, because stop!'s set-once reason has already
      # been won. So this line is the only record that work was dropped.
      it "logs how many activated jobs it discarded" do
        2.times { |i| runner.send(:buffer_job, build_test_job(key: i)) }

        lines = capture_busybee_log { runner.kill! }

        expect(lines.grep(/\AWARN/)).
          to eq(["WARN [busybee] Discarding 2 buffered job(s) on kill! of (anonymous worker)"])
      end

      it "says nothing when there was nothing in hand to discard" do
        expect(capture_busybee_log { runner.kill! }.grep(/Discarding/)).to be_empty
      end

      # The buffer clear is what cuts a graceful drain short: the drain's next
      # non-blocking pop finds nothing and breaks, so no separate "have we been
      # killed?" guard is needed in the loop. Remove the clear and this reddens
      # with all three jobs handed back one wire call at a time.
      it "cuts short a graceful drain already in progress" do
        handed_back = []
        3.times { |i| runner.send(:buffer_job, build_test_job(key: i)) }
        allow(client).to receive(:fail_job) do |key, *|
          handed_back << key
          runner.kill!
        end

        runner.send(:handle_remaining_jobs_in_buffer)

        expect(handed_back.length).to eq(1)
      end
    end
  end

  describe "on_job_activated wiring (inline mode)" do
    around { |example| isolate_busybee_hooks { example.run } }

    it "fires on_job_activated with source: :stream, not buffered (inline)" do
      captured = nil
      Busybee.on_job_activated { |job| captured = job }

      allow(client).to receive(:open_job_stream) do
        allow(stream).to receive(:each).and_yield(job)
        stream
      end
      allow(worker_class).to receive(:perform_job) { runner.stop! }

      runner.run!

      expect(captured.source).to eq(:stream)
      expect(captured.buffered?).to be(false)
    end
  end

  describe "on_job_activated wiring (buffered mode)" do
    subject(:runner) { described_class.new(queue_worker_class, runtime_config: runtime_config, client: client) }

    let(:runtime_config) { Busybee::RuntimeConfig.new.resolve_for(queue_worker_class) }
    let(:queue_worker_class) do
      Class.new(Busybee::Worker) do
        job_type "test_worker"

        def perform; end
      end
    end
    let(:stream_gate) { Concurrent::Event.new }

    before { allow(stream).to receive(:close) { stream_gate.set } }
    around { |example| isolate_busybee_hooks { example.run } }

    it "fires on_job_activated with source: :stream, buffered" do
      streamed_job = build_test_job(key: 42, retries: 1)
      captured = nil
      Busybee.on_job_activated { |job| captured = job }

      allow(client).to receive(:open_job_stream) do
        allow(stream).to receive(:each) do |&block|
          block.call(streamed_job)
          stream_gate.wait
        end
        stream
      end
      allow(queue_worker_class).to receive(:perform_job) { runner.stop! }

      runner.run!

      expect(captured.source).to eq(:stream)
      expect(captured.buffered?).to be(true)
    end
  end
end
