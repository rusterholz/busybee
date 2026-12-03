# frozen_string_literal: true

require "concurrent"

RSpec.describe Busybee::Runner::TeardownClock do
  subject(:clock) { described_class.new }

  it "has no deadline before it starts" do
    expect([clock.started?, clock.decided?, clock.remaining, clock.elapsed_ms]).to eq([false, false, nil, nil])
  end

  it "counts down from its start, and starts once" do
    clock.start!(0.2)
    sleep 0.05

    aggregate_failures do
      expect(clock.start!(10)).to be(false)
      expect(clock.remaining).to be_between(0.1, 0.16)
      expect(clock.elapsed_ms).to be_between(45, 100)
    end
  end

  it "expires, never going below zero" do
    clock.start!(0.02)
    sleep 0.04

    expect(clock.remaining).to eq(0)
  end

  it "tells a watcher once it starts, or at once if it has" do
    early = Concurrent::Event.new
    clock.notify(early)
    clock.start!(1)
    late = Concurrent::Event.new
    clock.notify(late)

    expect([early.set?, late.set?, clock.decided?]).to eq([true, true, true])
  end

  it "tells a watcher when canceled, and never starts after" do
    watcher = Concurrent::Event.new
    clock.notify(watcher)
    clock.cancel!

    expect([watcher.set?, clock.decided?, clock.start!(1), clock.remaining]).to eq([true, true, false, nil])
  end

  describe "#pause" do
    it "stands still while paused, then moves the deadline out by the pause" do
      clock.start!(0.1)
      during = clock.pause do
        sleep 0.15
        clock.remaining
      end

      aggregate_failures do
        expect(during).to be > 0.09
        expect(clock.remaining).to be_within(0.03).of(0.09)
        expect(clock.elapsed_ms).to be >= 150
      end
    end

    it "runs through the pause when asked to" do
      clock.start!(0.1)
      clock.pause do
        sleep 0.15
        expect(clock.remaining(through_pauses: true)).to eq(0)
      end
    end

    it "counts overlapping pauses on two threads once" do
      clock.start!(0.1)
      inner = Concurrent::Event.new
      other = Thread.new { clock.pause { inner.wait(1) } }
      sleep 0.02
      clock.pause { sleep 0.1 }
      sleep 0.05
      inner.set
      other.join

      expect(clock.remaining).to be_within(0.03).of(0.09)
    end

    it "does nothing before the start" do
      expect(clock.pause { :done }).to eq(:done)
      expect(clock.remaining).to be_nil
    end

    it "stands still from a start inside it" do
      clock.pause do
        clock.start!(0.1)
        sleep 0.05
        expect(clock.remaining).to be_within(0.01).of(0.1)
      end
    end
  end

  describe "#counting" do
    it "runs the clock inside a pause, and not_counting stands it still again" do
      clock.start!(0.2)
      clock.pause do
        sleep 0.05
        clock.counting do
          sleep 0.05
          clock.not_counting { sleep 0.05 }
        end
      end

      expect(clock.remaining).to be_within(0.03).of(0.15)
    end

    it "changes nothing outside a pause" do
      clock.start!(0.1)
      clock.counting { sleep 0.05 }

      expect(clock.remaining).to be_within(0.03).of(0.05)
    end
  end
end
