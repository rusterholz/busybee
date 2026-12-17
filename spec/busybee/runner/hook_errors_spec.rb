# frozen_string_literal: true

# hooks.md § When Hooks Raise, claim by claim, through a test worker (the base
# Runner's own activation, execution and teardown): what a hook's error does to
# the job, the worker and the hooks after it.
RSpec.describe "an error raised by a hook" do # rubocop:disable RSpec/DescribeClass
  around { |example| isolate_busybee_hooks { example.run } }

  def worker_class(shutdown_on: [], auto: true, &perform)
    perform ||= proc { {} }
    Class.new(Busybee::Worker) do
      job_type "hook_errors"
      shutdown_on(*shutdown_on) unless shutdown_on.empty?
      complete_job_on_success auto
      define_method(:perform, &perform)
    end
  end

  # n jobs through one worker, then a stop if nothing stopped it. Counting by
  # prepend: a subclass would lose the worker's per-class configuration.
  def run_jobs(klass, count: 3, client: build_test_client)
    performs = Concurrent::AtomicFixnum.new(0)
    klass.prepend(Module.new { define_method(:perform) { performs.increment && super() } })
    worker = start_test_worker(klass, client: client)
    jobs = Array.new(count) { |i| build_test_job(type: "hook_errors", client: client, key: 100 + i) }
    begin
      worker.activate(jobs)
    rescue Busybee::Worker::Shutdown
      nil
    end
    worker.stop! unless worker.stopping?
    { reason: worker.stop_reason, jobs: jobs, statuses: jobs.map(&:status), client: client, performs: performs.value }
  end

  def with_gem_shutdown_on(*classes)
    saved = Busybee.instance_variable_get(:@shutdown_on_errors)
    Busybee.shutdown_on_errors = classes
    yield
  ensure
    Busybee.instance_variable_set(:@shutdown_on_errors, saved)
  end

  def publishing_worker(**) = worker_class(**) { client.publish_message("m", correlation_key: "k") && {} }

  describe "from a perform hook, which takes perform's path" do
    it "fails the job from before_perform, without running perform" do
      Busybee.before_perform { raise "boom" }
      outcome = run_jobs(worker_class, count: 1)

      expect([outcome[:jobs].first.status, outcome[:jobs].first.error&.message,
              outcome[:performs]]).to eq([:failed, "boom", 0])
    end

    it "fails the job from around_perform after perform.call" do
      Busybee.around_perform do |_job, perform|
        perform.call
        raise "boom"
      end
      outcome = run_jobs(worker_class, count: 1)

      expect([outcome[:jobs].first.status, outcome[:jobs].first.error&.message]).to eq([:failed, "boom"])
    end

    it "is logged from after_perform against a job already completed, as perform's would be" do
      Busybee.after_perform { raise "boom" }
      outcome = nil
      log = capture_busybee_log { outcome = run_jobs(worker_class, count: 1) }

      aggregate_failures do
        expect([outcome[:jobs].first.status, outcome[:reason]]).to eq(%i[complete signal])
        expect(log.grep(/Ignoring error from hook_errors job #100, already complete/).size).to eq(1)
      end
    end

    it "fails a job left unresolved from after_perform" do
      Busybee.after_perform { raise "boom" }
      outcome = run_jobs(worker_class(auto: false), count: 1)

      expect([outcome[:jobs].first.status, outcome[:jobs].first.error&.message]).to eq([:failed, "boom"])
    end

    it "stops the worker from after_perform when it matches the worker's shutdown_on" do
      Busybee.after_perform { raise IOError, "db gone" }
      outcome = run_jobs(worker_class(shutdown_on: [IOError]))

      expect([outcome[:reason], outcome[:performs]]).to eq([:unhealthy, 1])
    end

    it "is logged from after_perform against a job perform's own error already failed" do
      Busybee.after_perform { raise "metrics backend down" }
      outcome = nil
      log = capture_busybee_log { outcome = run_jobs(worker_class { raise ArgumentError, "bad order" }, count: 1) }
      job = outcome[:jobs].first

      aggregate_failures do
        expect([job.status, job.error&.message, outcome[:reason]]).to eq([:failed, "bad order", :signal])
        expect(log.grep(/metrics backend down/).size).to eq(1)
      end
    end

    # operating.md: a poison pill is never the job's failure; the worker stops as crash.
    {
      "an error" => -> { raise "metrics backend down" },
      "a Shutdown" => -> { raise Busybee::Worker::Shutdown, "after_perform's" }
    }.each do |raised, hook|
      it "is logged from after_perform, raising #{raised}, while a poison pill unwinds, which still ends the run" do
        Busybee.after_perform(&hook)
        client = build_test_client
        worker = start_test_worker(worker_class { raise NotImplementedError, "poison" }, client: client)
        jobs = Array.new(2) { |i| build_test_job(type: "hook_errors", client: client, key: 100 + i) }
        error = begin
          worker.activate(jobs)
        rescue NotImplementedError => e
          e
        end

        expect([error&.message, worker.stop_reason, jobs.map(&:status), Busybee::Runner.exit_immediately_reason]).
          to eq(["poison", :crash, %i[ready ready], :crash])
      end
    end
  end

  describe "from before_call" do
    it "keeps the call off the wire and reaches the caller" do
      Busybee.before_call(rpc: :publish_message) { raise "nope" }
      seen = nil
      klass = worker_class do
        client.publish_message("m", correlation_key: "k")
      rescue StandardError => e
        seen = e
        raise
      end
      outcome = run_jobs(klass, count: 1)

      expect([outcome[:client].received(:publish_message).size, seen&.message, outcome[:jobs].first.status]).
        to eq([0, "nope", :failed])
    end
  end

  describe "from an observing hook, which is logged and swallowed" do
    it "lets the next on_job_executed hook fire, and every job run" do
      seen = []
      Busybee.on_job_executed { raise "observer down" }
      Busybee.on_job_executed { |job| seen << job.key }
      outcome = run_jobs(worker_class)

      expect([outcome[:performs], seen.size, outcome[:reason]]).to eq([3, 3, :signal])
    end

    it "lets the job run from on_job_activated" do
      Busybee.on_job_activated { raise "observer down" }
      outcome = run_jobs(worker_class, count: 2)

      expect([outcome[:performs], outcome[:statuses]]).to eq([2, %i[complete complete]])
    end

    it "lets perform run from around_job_execution before it yields" do
      Busybee.around_job_execution { |_job, _perform| raise "observer down" }
      outcome = run_jobs(worker_class, count: 2)

      expect([outcome[:performs], outcome[:statuses]]).to eq([2, %i[complete complete]])
    end

    it "still sends the call from around_call before it continues" do
      Busybee.around_call(rpc: :complete_job) { |_call, _continue| raise "observer down" }
      outcome = run_jobs(worker_class, count: 1)

      expect([outcome[:client].received(:complete_job).size, outcome[:jobs].first.status]).to eq([1, :complete])
    end

    it "leaves the job complete and the worker running from after_call on automatic completion" do
      Busybee.after_call(rpc: :complete_job) { raise "observer down" }
      outcome = run_jobs(worker_class, count: 2)

      expect([outcome[:performs], outcome[:statuses], outcome[:reason]]).to eq([2, %i[complete complete], :signal])
    end

    it "logs the error's class, message and origin" do
      Busybee.on_job_executed { raise ArgumentError, "observer down" }
      log = capture_busybee_log { run_jobs(worker_class, count: 1) }

      expect(log.grep(/Ignoring error raised by a hook/).first).
        to match(/at .*hook_errors_spec\.rb:\d+.*ArgumentError: observer down/)
    end
  end

  describe "a Shutdown from on_job_activated" do
    it "stops the worker before any perform and hands every job back" do
      Busybee.on_job_activated { raise Busybee::Worker::Shutdown, "replica lag" }
      outcome = run_jobs(worker_class)

      expect([outcome[:reason], outcome[:performs], outcome[:client].received(:fail_job).map(&:jobKey)]).
        to eq([:unhealthy, 0, [100, 101, 102]])
    end

    it "declares the stop before the handback, so T1 and on_job_not_executed both read unhealthy" do
      seen = reasons_seen
      Busybee.on_job_activated { raise Busybee::Worker::Shutdown, "replica lag" }
      run_jobs(worker_class, count: 1)

      expect(seen).to eq([%i[on_worker_stop_requested unhealthy], %i[on_job_not_executed unhealthy]])
    end
  end

  # The stop reason as T1's carrier and the handed-back job's worker carrier report it.
  def reasons_seen
    seen = []
    Busybee.on_worker_stop_requested { |status| seen << [:on_worker_stop_requested, status.reason] }
    Busybee.on_job_not_executed { |job| seen << [:on_job_not_executed, job.worker_status.reason] }
    seen
  end

  describe "a Shutdown from around_job_execution" do
    def closers
      seen = []
      Busybee.on_job_executed { |job| seen << [:executed, job.key] }
      Busybee.on_job_not_executed { |job| seen << [:not_executed, job.key] }
      seen
    end

    def handbacks(outcome) = outcome[:client].received(:fail_job).map { |r| [r.jobKey, r.errorMessage, r.retries] }

    it "hands every job back, retries intact, when raised before the chain yields" do
      seen = closers
      Busybee.around_job_execution { raise Busybee::Worker::Shutdown, "replica lag" }
      outcome = run_jobs(worker_class)

      expect([outcome[:reason], outcome[:performs], handbacks(outcome), seen]).
        to eq([:unhealthy, 0, [100, 101, 102].map { |key| [key, "Worker shutting down", 3] },
               [100, 101, 102].map { |key| [:not_executed, key] }])
    end

    it "leaves a handed-back job unexecuted and uncounted, as activation's handback does" do
      Busybee.around_job_execution { raise Busybee::Worker::Shutdown, "replica lag" }
      totals = []
      Busybee.on_worker_shutdown { |status| totals << status.total_job_count }
      outcome = run_jobs(worker_class, count: 1)

      expect([outcome[:jobs].first.status, outcome[:jobs].first.timestamps.executed_at, totals]).
        to eq([:ready, nil, [0]])
    end

    it "declares the stop before the handback, so T1 and on_job_not_executed both read unhealthy" do
      seen = reasons_seen
      Busybee.around_job_execution { raise Busybee::Worker::Shutdown, "replica lag" }
      run_jobs(worker_class, count: 1)

      expect(seen).to eq([%i[on_worker_stop_requested unhealthy], %i[on_job_not_executed unhealthy]])
    end

    it "hands the job back for a shutdown_on match raised before the chain yields" do
      seen = closers
      Busybee.around_job_execution { raise IOError, "db gone" }
      outcome = run_jobs(worker_class(shutdown_on: [IOError]), count: 1)

      expect([outcome[:reason], handbacks(outcome), seen]).
        to eq([:unhealthy, [[100, "Worker shutting down", 3]], [[:not_executed, 100]]])
    end

    it "hands back nothing once perform_job has run, even for a job it left unresolved" do
      seen = closers
      Busybee.around_job_execution do |_job, perform|
        perform.call
        raise Busybee::Worker::Shutdown, "after the work"
      end
      outcome = run_jobs(worker_class(auto: false), count: 1)

      expect([outcome[:reason], outcome[:statuses], handbacks(outcome), seen]).
        to eq([:unhealthy, [:ready], [], [[:executed, 100]]])
    end

    it "hands back nothing for a job on_job_activated already resolved" do
      seen = closers
      Busybee.on_job_activated(&:complete!)
      Busybee.around_job_execution { raise Busybee::Worker::Shutdown, "replica lag" }
      outcome = run_jobs(worker_class, count: 1)

      expect([outcome[:statuses], handbacks(outcome), seen]).to eq([[:complete], [], [[:executed, 100]]])
    end
  end

  describe "a Shutdown from below, rescued in observing middleware" do
    def swallow_in_around_job_execution(rescued = Exception)
      Busybee.around_job_execution do |_job, perform|
        perform.call
      rescue rescued
        nil
      end
    end

    it "still stops the worker when perform raised it, after failing the job, and outer middleware sees it" do
      seen = []
      Busybee.around_job_execution do |_job, perform|
        perform.call
      rescue Exception => e # rubocop:disable Lint/RescueException
        seen << e.class
        raise
      end
      swallow_in_around_job_execution
      outcome = run_jobs(worker_class { raise Busybee::Worker::Shutdown, "replica lag" })

      expect([outcome[:reason], outcome[:statuses], outcome[:performs], seen]).
        to eq([:unhealthy, %i[failed ready ready], 1, [Busybee::Worker::Shutdown]])
    end

    it "still stops the worker on a shutdown_on match, rescued as the Shutdown it arrives as" do
      swallow_in_around_job_execution(Busybee::Worker::Shutdown)
      outcome = run_jobs(worker_class(shutdown_on: [IOError]) { raise IOError, "db gone" })

      expect([outcome[:reason], outcome[:statuses]]).to eq([:unhealthy, %i[failed ready ready]])
    end

    it "still stops the worker on a stop around_perform raised over perform's error" do
      Busybee.around_perform do |_job, perform|
        perform.call
      rescue RuntimeError
        raise Busybee::Worker::Shutdown, "breaker open"
      end
      swallow_in_around_job_execution
      outcome = run_jobs(worker_class { raise "perform broke" })

      expect([outcome[:reason], outcome[:statuses]]).to eq([:unhealthy, %i[failed ready ready]])
    end

    it "still stops the worker on a stop an inner around_call escalated, rescued by an outer one" do
      outcome = with_gem_shutdown_on(IOError) do
        Busybee.around_call(rpc: :publish_message) do |_call, continue|
          continue.call
        rescue Exception # rubocop:disable Lint/RescueException
          nil
        end
        Busybee.around_call(rpc: :publish_message) { raise IOError, "db gone" }
        run_jobs(publishing_worker)
      end

      expect([outcome[:reason], outcome[:performs]]).to eq([:unhealthy, 1])
    end

    it "logs an error of its own raised over the Shutdown, which still stops the worker" do
      Busybee.around_job_execution do |_job, perform|
        perform.call
      rescue Busybee::Worker::Shutdown
        raise ArgumentError, "reporter down"
      end
      outcome = nil
      lines = capture_busybee_log { outcome = run_jobs(worker_class { raise Busybee::Worker::Shutdown, "replica lag" }) }

      expect([outcome[:reason], outcome[:statuses]]).to eq([:unhealthy, %i[failed ready ready]])
      expect(lines.grep(/Ignoring error raised by a hook/)).to contain_exactly(/\(ArgumentError: reporter down\)\z/)
    end

    context "when a hook raises a stop of its own over it" do
      # Registered first, so outermost: the messages of the stops that reach it.
      def stops_seen_outside
        seen = []
        Busybee.around_job_execution do |_job, perform|
          perform.call
        rescue Busybee::Worker::Shutdown => e
          seen << e.message
          raise
        end
        seen
      end

      def raise_over_shutdown(&raising)
        Busybee.around_job_execution do |_job, perform|
          perform.call
        rescue Busybee::Worker::Shutdown
          raising.call
        end
      end

      it "logs a Shutdown of its own, and the one from below stops the worker" do
        seen = stops_seen_outside
        raise_over_shutdown { raise Busybee::Worker::Shutdown, "breaker open" }
        outcome = nil
        lines = capture_busybee_log do
          outcome = run_jobs(worker_class { raise Busybee::Worker::Shutdown, "replica lag" }, count: 1)
        end

        expect([outcome[:reason], seen]).to match([:unhealthy, [start_with("replica lag")]])
        expect(lines.grep(/Ignoring error raised by a hook/)).to contain_exactly(/breaker open/)
      end

      it "logs an error of its own the worker shuts down on, and the one from below stops the worker" do
        seen = stops_seen_outside
        raise_over_shutdown { raise IOError, "db gone" }
        outcome = nil
        lines = capture_busybee_log do
          klass = worker_class(shutdown_on: [IOError]) { raise Busybee::Worker::Shutdown, "replica lag" }
          outcome = run_jobs(klass, count: 1)
        end

        expect([outcome[:reason], seen]).to match([:unhealthy, [start_with("replica lag")]])
        expect(lines.grep(/Ignoring error raised by a hook/)).to contain_exactly(/\(IOError: db gone\)\z/)
      end
    end
  end

  describe "a fire alarm from below, rescued in observing middleware" do
    def rescuing_everything(type, **filters)
      Busybee.public_send(type, **filters) do |_carrier, continuation|
        continuation.call
      rescue Exception # rubocop:disable Lint/RescueException
        nil
      end
    end

    # Two jobs through one worker, rescuing what ends the run.
    def run_until_alarm(klass, client: build_test_client)
      worker = start_test_worker(klass, client: client)
      jobs = Array.new(2) { |i| build_test_job(type: "hook_errors", client: client, key: 100 + i) }
      error = nil
      begin
        worker.activate(jobs)
      rescue NotImplementedError => e
        error = e
      end
      [error&.message, worker.stop_reason, jobs.map(&:status), Busybee::Runner.exit_immediately_reason]
    end

    it "unwinds as itself when perform raised it, ending the run" do
      rescuing_everything(:around_job_execution)

      expect(run_until_alarm(worker_class { raise NotImplementedError, "out of luck" })).
        to eq(["out of luck", :crash, %i[ready ready], :crash])
    end

    it "unwinds as itself when an inner around_call raised it, with the call never sent" do
      rescuing_everything(:around_call, rpc: :complete_job)
      Busybee.around_call(rpc: :complete_job) { raise NotImplementedError, "out of luck" }
      client = build_test_client

      expect(run_until_alarm(worker_class, client: client)).to eq(["out of luck", :crash, %i[ready ready], :crash])
      expect(client.received(:complete_job)).to be_empty
    end

    it "logs a Shutdown a hook raises over it, and still unwinds as itself" do
      Busybee.around_job_execution do |_job, perform|
        perform.call
      rescue NotImplementedError
        raise Busybee::Worker::Shutdown, "breaker open"
      end
      outcome = nil
      lines = capture_busybee_log do
        outcome = run_until_alarm(worker_class { raise NotImplementedError, "out of luck" })
      end

      expect(outcome).to eq(["out of luck", :crash, %i[ready ready], :crash])
      expect(lines.grep(/Ignoring error raised by a hook/)).to contain_exactly(/breaker open/)
    end

    it "is what leaves when a hook raises it over a Shutdown from below" do
      Busybee.around_job_execution do |_job, perform|
        perform.call
      rescue Busybee::Worker::Shutdown
        raise NotImplementedError, "out of luck"
      end

      expect(run_until_alarm(worker_class { raise Busybee::Worker::Shutdown, "replica lag" }).first(2)).
        to eq(["out of luck", :crash])
    end
  end

  describe "a Shutdown from before_perform" do
    it "fails the job at hand, spending a retry, and hands the rest back" do
      Busybee.before_perform { raise Busybee::Worker::Shutdown, "replica lag" }
      outcome = run_jobs(worker_class)

      expect([outcome[:reason], outcome[:statuses], outcome[:client].received(:fail_job).map(&:retries)]).
        to eq([:unhealthy, %i[failed ready ready], [2, 3, 3]])
    end
  end

  describe "an error matching shutdown_on" do
    it "stops the worker from on_job_executed" do
      Busybee.on_job_executed { raise IOError, "db gone" }
      outcome = run_jobs(worker_class(shutdown_on: [IOError]))

      expect([outcome[:reason], outcome[:performs]]).to eq([:unhealthy, 1])
    end

    it "stops the worker from on_job_activated, before perform" do
      Busybee.on_job_activated { raise IOError, "db gone" }
      outcome = run_jobs(worker_class(shutdown_on: [IOError]))

      expect([outcome[:reason], outcome[:performs]]).to eq([:unhealthy, 0])
    end

    it "is swallowed from after_call when only the worker lists it" do
      Busybee.after_call(rpc: :publish_message) { raise IOError, "x" }
      outcome = run_jobs(publishing_worker(shutdown_on: [IOError]))

      expect([outcome[:reason], outcome[:performs]]).to eq([:signal, 3])
    end

    it "stops the worker from after_call when Busybee.shutdown_on_errors lists it" do
      outcome = with_gem_shutdown_on(IOError) do
        Busybee.after_call(rpc: :publish_message) { raise IOError, "x" }
        run_jobs(publishing_worker)
      end

      expect([outcome[:reason], outcome[:performs]]).to eq([:unhealthy, 1])
    end

    it "reaches around_job_execution's perform.call as a Shutdown" do
      seen = nil
      Busybee.around_job_execution do |_job, perform|
        perform.call
      rescue Exception => e # rubocop:disable Lint/RescueException
        seen = e.class
        raise
      end
      run_jobs(worker_class(shutdown_on: [IOError]) { raise IOError, "x" }, count: 1)

      expect(seen).to eq(Busybee::Worker::Shutdown)
    end
  end

  describe "an escalation" do
    it "keeps the hooks registered after it, for that moment, from firing" do
      seen = []
      Busybee.on_job_executed { raise Busybee::Worker::Shutdown, "x" }
      Busybee.on_job_executed { |job| seen << job.key }
      run_jobs(worker_class, count: 1)

      expect(seen).to eq([])
    end
  end

  describe "an error from the work a hook wrapped" do
    it "reaches the caller through around_call as the client raised it" do
      client = build_test_client
      client.on(:publish_message) { raise GRPC::NotFound, "no such" }
      Busybee.around_call(rpc: :publish_message) { |_call, continue| continue.call }
      seen = nil
      klass = worker_class(auto: false) do
        client.publish_message("m", correlation_key: "k")
      rescue StandardError => e
        seen = e
        complete!({})
      end
      run_jobs(klass, count: 1, client: client)

      expect([seen.class, seen&.grpc_status]).to eq([Busybee::GRPC::Error, :not_found])
    end

    it "never reaches a rescue around perform.call: the job has already failed" do
      seen = []
      Busybee.around_job_execution do |job, perform|
        perform.call
      rescue StandardError => e
        seen << [e.class, job.status]
        raise
      end
      outcome = run_jobs(worker_class { raise "perform broke" }, count: 1)

      expect([seen, outcome[:jobs].first.status]).to eq([[], :failed])
    end
  end

  describe "on_job_executed" do
    it "fires for every job the worker ran: completed, failed and short-circuited" do
      seen = []
      Busybee.on_job_executed { |job| seen << job.status }
      Busybee.before_perform { |job| job.complete!({}) if job.key == 102 }
      run_jobs(worker_class { job.key == 101 ? raise("x") : {} })

      expect(seen).to eq(%i[complete failed complete])
    end
  end
end
