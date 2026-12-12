# frozen_string_literal: true

require "busybee/testing"

RSpec.describe "before_perform hooks that gate a job" do # rubocop:disable RSpec/DescribeClass
  let(:fired) { [] }
  let(:client) { build_test_client }
  let(:job) { build_test_job(type: "ship_order", client: client) }
  let(:worker) do
    fired = self.fired
    Class.new(Busybee::Worker) do
      job_type "ship_order"
      strict_outputs false

      define_method(:perform) { fired << :perform }
    end
  end

  around { |example| isolate_busybee_hooks { example.run } }

  before do
    gate(:tenant_gate, "tenant paused")
    gate(:carrier_gate, "carrier down")
    Busybee.around_perform do |_job, perform|
      fired << :around_perform
      perform.call
    end
    Busybee.after_perform { fired << :after_perform }
  end

  def gate(name, message)
    Busybee.before_perform(job_type: "ship_order") do |job|
      fired << name
      job.fail!(message)
    end
  end

  it "settles the job at the first gate and skips the rest of the perform family" do
    lines = capture_busybee_log { execute_worker(worker, job: job) }

    expect(fired).to eq([:tenant_gate])
    expect(client.received(:fail_job).map(&:errorMessage)).to eq(["tenant paused"])
    expect(client.received(:complete_job)).to be_empty
    expect(job).to be_failed
    expect(job.error_message).to eq("tenant paused")
    expect(lines.grep(/\A(WARN|ERROR)/)).to be_empty
  end
end
