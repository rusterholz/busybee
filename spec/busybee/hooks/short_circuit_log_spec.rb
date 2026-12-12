# frozen_string_literal: true

require "busybee/testing"

RSpec.describe "The line reporting a short-circuited job" do # rubocop:disable RSpec/DescribeClass
  let(:worker) do
    Class.new(Busybee::Worker) do
      job_type "ship_order"
      strict_outputs false

      def perform = nil
    end
  end
  let(:job) { build_test_job(type: "ship_order", key: 42) }
  let(:plain) { "INFO [busybee] Skipping perform for ship_order job #42, already resolved by a hook" }
  let(:with_hooks) do
    "INFO [busybee] Skipping perform and one or more perform hooks for ship_order job #42, already resolved by a hook"
  end

  around { |example| isolate_busybee_hooks { example.run } }

  def skipping_lines = capture_busybee_log { execute_worker(worker, job: job) }.grep(/Skipping perform/)

  def resolve_in(type)
    Busybee.public_send(type) do |job, perform|
      job.complete!(early: true)
      perform&.call
    end
  end

  context "when a before_perform hook resolves the job" do
    before { resolve_in(:before_perform) }

    it "reads as before when no other perform hook is registered" do
      expect(skipping_lines).to eq([plain])
    end

    it "names skipped hooks when a later before_perform stood down" do
      Busybee.before_perform { nil }

      expect(skipping_lines).to eq([with_hooks])
    end

    it "names skipped hooks when around_perform was never entered" do
      Busybee.around_perform { |_job, perform| perform.call }

      expect(skipping_lines).to eq([with_hooks])
    end

    it "names skipped hooks when an after_perform matching the resolved job didn't fire" do
      Busybee.after_perform(status: :complete) { nil }

      expect(skipping_lines).to eq([with_hooks])
    end

    it "leaves out an after_perform whose filters the resolved job doesn't match" do
      Busybee.after_perform(status: :failed) { nil }

      expect(skipping_lines).to eq([plain])
    end
  end

  context "when an on_job_activated hook resolves the job" do
    before { resolve_in(:on_job_activated) }

    it "reads as before when no perform hook is registered" do
      expect(skipping_lines).to eq([plain])
    end

    it "counts a before_perform filtered on its moment's own status and error as skipped" do
      Busybee.before_perform(status: :ready, error: false) { nil }

      expect(skipping_lines).to eq([with_hooks])
    end

    it "counts an around_perform filtered the same way as skipped" do
      Busybee.around_perform(status: :ready, error: false) { |_job, perform| perform.call }

      expect(skipping_lines).to eq([with_hooks])
    end
  end

  context "when around_job_execution resolves the job before perform.call" do
    before { resolve_in(:around_job_execution) }

    it "reads as before when no perform hook is registered" do
      expect(skipping_lines).to eq([plain])
    end

    it "names skipped hooks when a before_perform never fired" do
      Busybee.before_perform { nil }

      expect(skipping_lines).to eq([with_hooks])
    end
  end

  context "when around_perform resolves the job before perform.call" do
    before { resolve_in(:around_perform) }

    it "reads as before: the chain ran every around_perform hook" do
      Busybee.around_perform { |_job, perform| perform.call }

      expect(skipping_lines).to eq([plain])
    end

    it "names skipped hooks when an after_perform didn't fire" do
      Busybee.after_perform { nil }

      expect(skipping_lines).to eq([with_hooks])
    end
  end
end
