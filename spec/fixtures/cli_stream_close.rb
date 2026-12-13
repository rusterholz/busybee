# frozen_string_literal: true

# Spawned by spec/busybee/cli/exit_status_spec.rb. Runs the real CLI once, on a
# streaming worker whose job stream the in-process gateway closes at once, and
# exits however the CLI does, logging to stdout. With "failing_stop_requested"
# as its argument, on_worker_stop_requested raises a NoMemoryError on the
# stream reader, and on_worker_shutdown holds the run until the reader has
# logged it; with "unhealthy_start", on_worker_started raises a Shutdown.
require "concurrent"
require "logger"

require "busybee"
require "busybee/cli"
require_relative "../support/fault_injection_gateway"

gateway = FaultInjectionGateway.new.start
gateway.on(:stream_activated_jobs) { [] }

Object.const_set(:ClosingStreamWorker, Class.new(Busybee::Worker) do
  job_type "closing_stream"
  worker_mode :streaming

  def perform = {}
end)

logger = Logger.new($stdout)
if ARGV.first == "failing_stop_requested"
  reader_logged = Concurrent::Event.new
  logger.define_singleton_method(:error) do |line|
    super(line).tap { reader_logged.set if line.include?("unrecoverable error while") }
  end
  Busybee.on_worker_stop_requested { |_status| raise NoMemoryError, "out of memory" }
  Busybee.on_worker_shutdown { |_status| reader_logged.wait(5) }
end
if ARGV.first == "unhealthy_start"
  Busybee.on_worker_started { |_status| raise Busybee::Worker::Shutdown, "replica lagging" }
end

Busybee.credential_type = :insecure
Busybee.logger = logger
begin
  Busybee::CLI.new(["-a", gateway.address, "ClosingStreamWorker"]).run
ensure
  gateway.stop # a gRPC server still serving at exit segfaults the interpreter's teardown
end
