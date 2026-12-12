# frozen_string_literal: true

require "busybee/runner/app_boundary"
require "busybee/runner/exit_immediately"
require "busybee/worker/shutdown"

RSpec.describe Busybee::Runner::AppBoundary do
  around do |example|
    original = described_class.wrapper
    example.run
  ensure
    described_class.wrapper = original
  end

  # A host boundary that records each entry and, like Rails' executor.wrap, reports
  # whatever escapes it before re-raising.
  let(:entries) { [] }
  let(:reported) { [] }

  def install_reporting_host
    described_class.wrapper = lambda do |source, &block|
      entries << source
      block.call
    rescue Exception => e # rubocop:disable Lint/RescueException
      reported << e
      raise
    end
  end

  describe "with no host app" do
    it "runs the block and returns its value" do
      expect(described_class.around("job.busybee") { :done }).to eq(:done)
    end

    it "lets a Shutdown through as the same object" do
      shutdown = Busybee::Worker::Shutdown.new("stop")

      expect { described_class.around("job.busybee") { raise shutdown } }.to raise_error(be(shutdown))
    end
  end

  describe "with a host app's boundary" do
    before { install_reporting_host }

    it "enters it once per call, naming the source, and returns the block's value" do
      result = described_class.around("worker.busybee") { :done }

      expect([result, entries]).to eq([:done, ["worker.busybee"]])
    end

    it "carries a Shutdown past it unreported, the same object with its cause" do
      trigger = RuntimeError.new("replica lag")
      shutdown = begin
        begin
          raise trigger
        rescue RuntimeError
          raise Busybee::Worker::Shutdown
        end
      rescue Busybee::Worker::Shutdown => e
        e
      end

      expect { described_class.around("job.busybee") { raise shutdown } }.
        to raise_error(be(shutdown).and(having_attributes(cause: trigger)))
      expect(reported).to be_empty
    end

    it "leaves every other error to the host, which sees it escape" do
      bug = NoMethodError.new("busybee bug")

      expect { described_class.around("job.busybee") { raise bug } }.to raise_error(be(bug))
      expect(reported).to eq([bug])
    end

    it "is skipped once the fire alarm is raised" do
      Module.new.extend(Busybee::Runner::ExitImmediately).exit_immediately!(reason: :crash)

      expect(described_class.around("job.busybee") { :done }).to eq(:done)
      expect(entries).to be_empty
    end
  end

  it "reads the fire alarm without offering to raise it" do
    expect(described_class).not_to respond_to(:exit_immediately!, :exit_immediately_reason, :pulls_fire_alarm?)
  end
end
