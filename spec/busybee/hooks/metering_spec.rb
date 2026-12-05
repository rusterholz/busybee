# frozen_string_literal: true

require "busybee/testing"

# Hooks::Metering.metered_by, with the teardown clock a stop's handbacks meter.
# Each example starts 10 s of deadline; a hook's own code takes 1 s, the work
# around or below it 3 s.
RSpec.describe "a metered hook run" do # rubocop:disable RSpec/DescribeClass
  let(:time) { SteppedClock.new }
  let(:clock) { Busybee::Runner::TeardownClock.new(now: time) }
  let(:target) { build_test_job(type: "metered") }

  around { |example| isolate_busybee_hooks { example.run } }

  def slow_logger = Logger.new(StringIO.new).tap { |logger| logger.formatter = proc { time.advance(3) && "" } }

  def remaining_after(type, &core)
    clock.start!(10)
    clock.pause { Busybee::Hooks::Metering.metered_by(clock) { Busybee::Hooks.run_chain(type, target, safe: true, &core) } }
    clock.remaining
  end

  it "counts an around hook's own code, not what its continuation runs" do
    Busybee.around_job_execution do |_job, perform|
      time.advance(1)
      perform.call
    end

    expect(remaining_after(:around_job_execution) { time.advance(3) }).to eq(9)
  end

  it "counts a flat hook's code, not the work around it" do
    Busybee.on_job_not_executed { |_job| time.advance(1) }
    clock.start!(10)
    clock.pause do
      Busybee::Hooks::Metering.metered_by(clock) do
        time.advance(3)
        Busybee::Hooks.run(:on_job_not_executed, target)
      end
    end

    expect(clock.remaining).to eq(9)
  end

  it "doesn't count busybee's log writes from inside a hook" do
    Busybee.logger = slow_logger
    Busybee.on_job_not_executed do |_job|
      time.advance(1)
      Busybee::Logging.info("from a hook")
    end
    clock.start!(10)
    clock.pause { Busybee::Hooks::Metering.metered_by(clock) { Busybee::Hooks.run(:on_job_not_executed, target) } }

    expect(clock.remaining).to eq(9)
  end

  it "keeps a meter nested in a counted hook from losing a count it never took" do
    Busybee.logger = slow_logger
    inner = Busybee::Runner::TeardownClock.new(now: time)
    Busybee.on_job_not_executed do |_job|
      inner.start!(10)
      inner.pause { Busybee::Hooks::Metering.metered_by(inner) { Busybee::Logging.info("nested") } }
    end
    clock.pause { Busybee::Hooks::Metering.metered_by(clock) { Busybee::Hooks.run(:on_job_not_executed, target) } }

    expect(inner.remaining).to eq(10)
  end

  it "meters nothing outside the block" do
    Busybee.on_job_not_executed { |_job| time.advance(1) }
    clock.start!(10)
    clock.pause { Busybee::Hooks.run(:on_job_not_executed, target) }

    expect(clock.remaining).to eq(10)
  end
end
