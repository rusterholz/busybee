# frozen_string_literal: true

require "concurrent"

RSpec.describe Busybee::Runner::TeardownClock do
  subject(:clock) { described_class.new(now: time) }

  let(:time) { SteppedClock.new }

  it "has no deadline before it starts" do
    expect([clock.started?, clock.decided?, clock.remaining, clock.elapsed_ms]).to eq([false, false, nil, nil])
  end

  it "counts down from its start, and starts once" do
    clock.start!(10)
    time.advance(3)

    expect([clock.start!(99), clock.remaining, clock.elapsed_ms]).to eq([false, 7, 3000])
  end

  it "expires, never going below zero" do
    clock.start!(1)
    time.advance(2)

    expect(clock.remaining).to eq(0)
  end

  it "reads the system's monotonic clock by default" do
    real = described_class.new
    before = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    real.start!(10)
    sleep 0.01
    elapsed = real.elapsed_ms
    waited = Process.clock_gettime(Process::CLOCK_MONOTONIC) - before

    expect([elapsed, real.remaining]).to match([be_between(10, (waited * 1000).ceil), be < 10])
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
      clock.start!(10)
      time.advance(1)
      during = clock.pause do
        time.advance(4)
        clock.remaining
      end

      expect([during, clock.remaining, clock.elapsed_ms]).to eq([9, 9, 5000])
    end

    it "runs through the pause when asked to" do
      clock.start!(10)
      read = clock.pause do
        time.advance(4)
        [clock.remaining(through_pauses: true), clock.remaining]
      end

      expect(read).to eq([6, 10])
    end

    it "counts overlapping pauses on two threads once" do
      clock.start!(10)
      entered = Concurrent::Event.new
      inner = Concurrent::Event.new
      other = Thread.new { clock.pause { entered.set && inner.wait(5) } }
      entered.wait(5)
      time.advance(1)
      clock.pause { time.advance(2) }
      time.advance(3)
      inner.set
      other.join(5)
      time.advance(4)

      expect(clock.remaining).to eq(6)
    end

    it "does nothing before the start" do
      expect(clock.pause { :done }).to eq(:done)
      expect(clock.remaining).to be_nil
    end

    it "stands still from a start inside it" do
      during = clock.pause do
        clock.start!(10)
        time.advance(5)
        clock.remaining
      end

      expect([during, clock.remaining]).to eq([10, 10])
    end
  end

  describe "#counting" do
    it "runs the clock inside a pause, and not_counting stands it still again" do
      clock.start!(20)
      clock.pause do
        time.advance(1)
        clock.counting do
          time.advance(2)
          clock.not_counting { time.advance(4) }
        end
      end

      expect(clock.remaining).to eq(18)
    end

    it "changes nothing outside a pause" do
      clock.start!(10)
      clock.counting { time.advance(3) }

      expect(clock.remaining).to eq(7)
    end
  end
end
