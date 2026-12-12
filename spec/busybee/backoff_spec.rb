# frozen_string_literal: true

require "busybee/backoff"

RSpec.describe Busybee::Backoff do
  subject(:backoff) { described_class.new(cap: 60) }

  it "starts at one second and doubles, by default" do
    expect((0..4).map { backoff.delay(_1) }).to eq([1, 2, 4, 8, 16])
  end

  it "never exceeds its cap" do
    expect([backoff.delay(5), backoff.delay(6), backoff.delay(1_000)]).to eq([32, 60, 60])
  end

  it "takes a cap below its initial delay as the delay" do
    expect(described_class.new(cap: 0.25).delay(0)).to eq(0.25)
  end

  it "holds a constant delay with a factor of 1" do
    constant = described_class.new(cap: 60, initial: 3, factor: 1)

    expect((0..3).map { constant.delay(_1) }).to eq([3, 3, 3, 3])
  end

  it "steps through its delays, one per call" do
    expect(Array.new(8) { backoff.next_delay }).to eq([1, 2, 4, 8, 16, 32, 60, 60])
  end

  it "starts over from its initial delay once reset" do
    3.times { backoff.next_delay }
    backoff.reset

    expect([backoff.next_delay, backoff.next_delay]).to eq([1, 2])
  end

  it "computes a step's delay apart from its own progress" do
    3.times { backoff.next_delay }

    expect([backoff.delay(0), backoff.next_delay]).to eq([1, 8])
  end
end
