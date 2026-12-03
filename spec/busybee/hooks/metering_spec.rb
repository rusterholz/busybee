# frozen_string_literal: true

require "busybee/testing"

# Hooks::Metering.metered_by, with the teardown clock a stop's handbacks meter.
RSpec.describe "a metered hook run" do # rubocop:disable RSpec/DescribeClass
  let(:clock) { Busybee::Runner::TeardownClock.new }
  let(:target) { build_test_job(type: "metered") }

  around { |example| isolate_busybee_hooks { example.run } }

  # 0.3 s of deadline; 0.05 s in the hook's own code, 0.15 s below its perform.call.
  def remaining_after(type, &core)
    clock.start!(0.3)
    clock.pause { Busybee::Hooks::Metering.metered_by(clock) { Busybee::Hooks.run_chain(type, target, safe: true, &core) } }
    clock.remaining
  end

  it "counts an around hook's own code, not what its continuation runs" do
    Busybee.around_job_execution do |_job, perform|
      sleep 0.05
      perform.call
    end

    expect(remaining_after(:around_job_execution) { sleep 0.15 }).to be_within(0.03).of(0.25)
  end

  it "counts a flat hook's code, not the work around it" do
    Busybee.on_job_not_executed { |_job| sleep 0.05 }
    clock.start!(0.3)
    clock.pause do
      Busybee::Hooks::Metering.metered_by(clock) do
        sleep 0.15
        Busybee::Hooks.run(:on_job_not_executed, target)
      end
    end

    expect(clock.remaining).to be_within(0.03).of(0.25)
  end

  it "doesn't count busybee's log writes from inside a hook" do
    Busybee.logger = Logger.new(StringIO.new).tap { |logger| logger.formatter = proc { sleep(0.15) && "" } }
    Busybee.on_job_not_executed do |_job|
      sleep 0.05
      Busybee::Logging.info("from a hook")
    end
    clock.start!(0.3)
    clock.pause { Busybee::Hooks::Metering.metered_by(clock) { Busybee::Hooks.run(:on_job_not_executed, target) } }

    expect(clock.remaining).to be_within(0.03).of(0.25)
  end

  it "keeps a meter nested in a counted hook from losing a count it never took" do
    Busybee.logger = Logger.new(StringIO.new).tap { |logger| logger.formatter = proc { sleep(0.15) && "" } }
    inner = Busybee::Runner::TeardownClock.new
    Busybee.on_job_not_executed do |_job|
      inner.start!(0.3)
      inner.pause { Busybee::Hooks::Metering.metered_by(inner) { Busybee::Logging.info("nested") } }
    end
    clock.pause { Busybee::Hooks::Metering.metered_by(clock) { Busybee::Hooks.run(:on_job_not_executed, target) } }

    expect(inner.remaining).to be_within(0.03).of(0.3)
  end

  it "meters nothing outside the block" do
    Busybee.on_job_not_executed { |_job| sleep 0.05 }
    clock.start!(0.3)
    clock.pause { Busybee::Hooks.run(:on_job_not_executed, target) }

    expect(clock.remaining).to be_within(0.03).of(0.3)
  end
end
