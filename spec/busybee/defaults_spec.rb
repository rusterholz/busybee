# frozen_string_literal: true

RSpec.describe Busybee::Defaults do
  it "defines DEFAULT_JOB_TIMEOUT_MS as 60 seconds" do
    expect(described_class::DEFAULT_JOB_TIMEOUT_MS).to eq(60_000)
  end

  it "defines DEFAULT_POLLING_REQUEST_TIMEOUT_MS as 60 seconds" do
    expect(described_class::DEFAULT_POLLING_REQUEST_TIMEOUT_MS).to eq(60_000)
  end

  it "defines DEFAULT_MAX_JOBS as 25" do
    expect(described_class::DEFAULT_MAX_JOBS).to eq(25)
  end

  it "defines DEFAULT_MESSAGE_TTL_MS as 10 seconds" do
    expect(described_class::DEFAULT_MESSAGE_TTL_MS).to eq(10_000)
  end

  it "defines DEFAULT_FAIL_JOB_BACKOFF_MS as 5 seconds" do
    expect(described_class::DEFAULT_FAIL_JOB_BACKOFF_MS).to eq(5_000)
  end

  it "defines DEFAULT_GRPC_RETRY_DELAY_MS as 500 milliseconds" do
    expect(described_class::DEFAULT_GRPC_RETRY_DELAY_MS).to eq(500)
  end

  it "defines DEFAULT_BACKPRESSURE_DELAY_MS as 2 seconds" do
    expect(described_class::DEFAULT_BACKPRESSURE_DELAY_MS).to eq(2_000)
  end

  it "defines DEFAULT_SHUTDOWN_WAIT_TIMEOUT_MS as 20 seconds" do
    expect(described_class::DEFAULT_SHUTDOWN_WAIT_TIMEOUT_MS).to eq(20_000)
  end

  it "defines DEFAULT_KEEPALIVE_INTERVAL_MS as 45 seconds" do
    expect(described_class::DEFAULT_KEEPALIVE_INTERVAL_MS).to eq(45_000)
  end

  it "defines DEFAULT_KEEPALIVE_TIMEOUT_MS as 20 seconds" do
    expect(described_class::DEFAULT_KEEPALIVE_TIMEOUT_MS).to eq(20_000)
  end
end
