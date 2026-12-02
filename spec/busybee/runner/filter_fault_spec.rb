# frozen_string_literal: true

# Hook filters, matched by busybee's own code, through a test worker: whatever
# the adopter's classes override, matching works and processing goes on; a fault
# in the matcher itself is busybee's crash, never a hook's error.
RSpec.describe "matching hook filters" do # rubocop:disable RSpec/DescribeClass
  around { |example| isolate_busybee_hooks { example.run } }

  let(:client) { build_test_client }
  let(:closing) { [] }

  before { Busybee.on_worker_shutdown { |status| closing << [status.reason, status.error&.message] } }

  def worker_class(superclass = Busybee::Worker)
    Class.new(superclass) do
      job_type "filter_fault"
      def perform = client.publish_message("m", correlation_key: "k") && {}
    end
  end

  # Three jobs through one worker, then a stop if nothing stopped it.
  def run_three(klass)
    jobs = (1..3).map { |key| build_test_job(type: "filter_fault", key: key, client: client) }
    worker = start_test_worker(klass, client: client)
    raised = begin
      worker.activate(jobs)
      nil
    rescue StandardError => e
      e
    end
    worker.stop! unless worker.stopping?
    { raised: raised, reason: worker.stop_reason, statuses: jobs.map(&:status) }
  end

  describe "the adopter's classes" do
    it "fires a hook filtered on a worker's superclass for its subclasses' jobs" do
      base = Class.new(Busybee::Worker)
      seen = []
      Busybee.on_job_executed(worker_class: base) { |job| seen << job.key }

      run_three(worker_class(base))

      expect(seen).to eq([1, 2, 3])
    end

    it "match the worker class as it is, not as its own name, is_a? and <= describe it" do
      klass = stub_const("ShipWorker", worker_class)
      klass.singleton_class.class_eval do
        define_method(:name) { "BillingWorker" }
        define_method(:is_a?) { |*| false }
        define_method(:<=) { |*| false }
      end
      seen = []
      Busybee.before_perform(worker_class: /Billing/) { |job| seen << [:before_perform, job.key] }
      Busybee.on_job_executed(worker_class: [klass, "ShipWorker"]) { |job| seen << [:on_job_executed, job.key] }

      outcome = run_three(klass)

      expect([outcome[:statuses], outcome[:reason], seen.map(&:first).tally]).
        to eq([%i[complete complete complete], :signal, { on_job_executed: 3 }])
    end
  end

  describe "a fault in the matcher" do
    # Stands in for a bug in busybee's own matching: one registration's match raises.
    def break_matching_for(type)
      broken = proc { |*| }
      Busybee::Hooks.register(type, broken)
      allow(Busybee::Hooks::Filters).to receive(:matches?).and_wrap_original do |original, hook, target|
        raise NoMethodError, "matcher bug" if hook[:callback].equal?(broken)

        original.call(hook, target)
      end
    end

    %i[on_job_activated around_job_execution on_job_executed].each do |type|
      it "stops the worker as a crash from #{type}, raising the error and reporting it at on_worker_shutdown" do
        break_matching_for(type)

        outcome = run_three(worker_class)

        expect([outcome[:reason], outcome[:raised]&.message, closing]).
          to eq([:crash, "matcher bug", [[:crash, "matcher bug"]]])
      end
    end

    it "aborts the start as a crash from on_worker_started" do
      break_matching_for(:on_worker_started)
      worker = nil

      expect { worker = start_test_worker(worker_class, client: client) }.to raise_error(NoMethodError, "matcher bug")
      expect(closing).to eq([[:crash, "matcher bug"]])
    end

    it "lets a stop already under way finish from on_worker_stopping, reporting it at on_worker_shutdown" do
      break_matching_for(:on_worker_stopping)

      outcome = run_three(worker_class)

      expect([outcome[:reason], outcome[:statuses], closing]).
        to eq([:signal, %i[complete complete complete], [[:signal, "matcher bug"]]])
    end

    it "keeps the call off the wire from before_call" do
      break_matching_for(:before_call)

      run_three(worker_class)

      expect(client.received(:publish_message)).to eq([])
    end
  end
end
