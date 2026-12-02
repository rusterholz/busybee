# frozen_string_literal: true

# Spawned by spec/busybee/cli/stop_claims_spec.rb. Runs the real CLI once, in
# the scenario named by its argument, against the in-process gateway, logging
# to stdout. "STATUS reason=" lines report what on_worker_shutdown received.
require "logger"

require "busybee"
require "busybee/cli"
require_relative "../support/fault_injection_gateway"

scenario = ARGV.fetch(0)
gateway = FaultInjectionGateway.new.start
feed = Queue.new # :end closes the job stream; :unavailable fails it
gateway.on(:complete_job) { Busybee::GRPC::CompleteJobResponse.new }
gateway.on(:fail_job) do
  sleep 1.0 if scenario == "slow_handback"
  Busybee::GRPC::FailJobResponse.new
end
gateway.on(:stream_activated_jobs) do
  Enumerator.new do |yielder|
    loop do
      item = feed.pop
      break if item == :end
      raise GRPC::Unavailable, "gateway went away" if item == :unavailable

      yielder << item
    end
  end
end
gateway.on(:activate_jobs) do |request|
  sleep 3 if request.requestTimeout.positive? # a long poll waits; hybrid's drain asks for none
  []
end

mode = { "polling_long_poll" => :polling, "hybrid_long_poll" => :hybrid }.fetch(scenario, :streaming)
Object.const_set(:StopClaimsWorker, Class.new(Busybee::Worker) do
  job_type "stop_claims"
  worker_mode mode
  polling(request_timeout: 3000) if mode == :polling
  define_method(:perform) do
    case scenario
    when "slow_perform", "second_signal_kill", "slow_handback", "sighup_busy" then sleep 1.0
    when "error_after_term" then sleep(1.0) && raise(NotImplementedError, "not here")
    when "unhealthy" then raise Busybee::Worker::Shutdown, "replica lag"
    when "crash" then raise NotImplementedError, "poison"
    end
    {}
  end
end)

case scenario
when "gateway_error" then feed << :unavailable
when "idle", "second_signal", "polling_long_poll", "hybrid_long_poll" then nil
else [1, 2, 3].each { |key| feed << FaultInjectionGateway.activated_job(type: "stop_claims", key: key) }
end

Busybee.on_worker_shutdown { |status| Busybee.logger.info("STATUS reason=#{status.reason}") }
Busybee.on_worker_stop_requested { sleep 30 } if scenario == "second_signal"
if scenario == "filter_crash" # a bug in busybee's own matching, standing in for one
  broken = proc { |_job| }
  Busybee.on_job_executed(&broken)
  Busybee::Hooks::Filters.singleton_class.prepend(Module.new do
    define_method(:matches?) do |hook, target|
      raise NoMethodError, "matcher bug" if hook[:callback].equal?(broken)

      super(hook, target)
    end
  end)
end

Busybee.credential_type = :insecure
Busybee.shutdown_wait_timeout = 1000
Busybee.logger = Logger.new($stdout)
worker = scenario == "no_such_worker" ? "NoSuchWorker" : "StopClaimsWorker"
begin
  Busybee::CLI.new(["-a", gateway.address, worker]).run
ensure
  feed << :end
  gateway.stop # a gRPC server still serving at exit segfaults the interpreter's teardown
end
