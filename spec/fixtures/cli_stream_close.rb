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

# Sets event once a streaming worker's main thread waits on its buffer, past its
# last look for a stop: only the stream reader can announce one from then on.
def when_waiting_on_the_buffer(event)
  Busybee::Runner::Streaming.prepend(Module.new do
    define_method(:process_buffered_jobs) do |**options|
      @job_buffer.singleton_class.prepend(Module.new do
        define_method(:pop) do |*args, **pop_options|
          event.set
          super(*args, **pop_options)
        end
      end)
      super(**options)
    end
  end)
end

gateway = FaultInjectionGateway.new.start
gateway.on(:stream_activated_jobs) { [] }

Object.const_set(:ClosingStreamWorker, Class.new(Busybee::Worker) do
  job_type "closing_stream"
  worker_mode :streaming

  def perform = {}
end)

logger = Logger.new($stdout)
if ARGV.first == "failing_stop_requested"
  waiting = Concurrent::Event.new
  when_waiting_on_the_buffer(waiting)
  gateway.on(:stream_activated_jobs) { Enumerator.new { |_| waiting.wait(5) } } # the stream ends only then
  reader_logged = Concurrent::Event.new
  logger.define_singleton_method(:error) do |line|
    super(line).tap { reader_logged.set if line.to_s.include?("unrecoverable error while") }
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
