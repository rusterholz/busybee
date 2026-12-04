# frozen_string_literal: true

# Spawned by spec/busybee/cli/stop_claims_spec.rb. Runs the real CLI once, in
# the scenario named by its argument, against the in-process gateway, logging
# to stdout. "STATUS <Worker> reason=" lines report what on_worker_shutdown received;
# "AT_EXIT" says the process ran its at_exit handlers.
require "logger"

require "busybee"
require "busybee/cli"
require_relative "../support/fault_injection_gateway"

scenario = ARGV.fetch(0)
multi = scenario.start_with?("multi_")
batch_hang = scenario.end_with?("not_executed_hang") # a polled batch, its first job outlasting the announcement
batch_given = Concurrent::AtomicBoolean.new(false)
announced = Concurrent::Event.new # StopClaimsWorker's on_worker_stop_requested has begun
sibling_stopping = Concurrent::Event.new # OtherWorker's on_worker_stop_requested has begun
gateway = FaultInjectionGateway.new.start
feeds = Hash.new { |all, type| all[type] = Queue.new } # per job type; :end closes a stream, :unavailable fails it
feed = feeds["stop_claims"]
feeds["other"] if multi
gateway.on(:complete_job) { Busybee::GRPC::CompleteJobResponse.new }
gateway.on(:fail_job) do
  sleep 1.0 if scenario == "slow_handback"
  Busybee::GRPC::FailJobResponse.new
end
gateway.on(:stream_activated_jobs) do |request|
  mine = feeds[request.type]
  Enumerator.new do |yielder|
    loop do
      item = mine.pop
      break if item == :end
      raise GRPC::Unavailable, "gateway went away" if item == :unavailable

      yielder << item
      Busybee.logger.info("STREAMED #{request.type} ##{item.key}") # onto a stream still open
    end
  end
end
gateway.on(:activate_jobs) do |request|
  raise GRPC::Unavailable, "gateway went away" if scenario == "polling_gateway_stop_requested_hang"
  if batch_hang && request.type == "stop_claims" && batch_given.make_true
    next [Busybee::GRPC::ActivateJobsResponse.new(
      jobs: [1, 2, 3].map { |key| FaultInjectionGateway.activated_job(type: "stop_claims", key: key) }
    )]
  end

  if request.type == "other" # whatever is queued as the request arrives, else nothing after the wait
    queued = []
    queued << feeds["other"].pop until feeds["other"].empty?
    next [Busybee::GRPC::ActivateJobsResponse.new(jobs: queued)] if queued.any?
  end
  sleep(request.type == "other" ? 0.2 : 3) if request.requestTimeout.positive? # hybrid's drain asks for none
  []
end

mode = { "polling_long_poll" => :polling, "hybrid_long_poll" => :hybrid,
         "polling_gateway_stop_requested_hang" => :polling, "polling_term_not_executed_hang" => :polling,
         "multi_polling_term_not_executed_hang" => :polling,
         "hybrid_closed_not_executed_hang" => :hybrid }.fetch(scenario, :streaming)
Object.const_set(:StopClaimsWorker, Class.new(Busybee::Worker) do
  job_type "stop_claims"
  worker_mode mode
  polling(request_timeout: 3000) if mode == :polling
  define_method(:perform) do
    case scenario
    when "slow_perform", "second_signal_kill", "slow_handback", "sighup_busy" then sleep 1.0
    when "error_after_term" then sleep(1.0) && raise(NotImplementedError, "not here")
    when "unhealthy", "shutdown_hang", "unhealthy_stop_requested_hang", "multi_shutdown_hang_self",
         "multi_stop_requested_hang_then_stopping", "multi_shutdown_hang_self_busy_sibling",
         "multi_claim_closes_sibling_intake", "multi_claim_closes_starting_streaming_sibling",
         "multi_claim_closes_starting_hybrid_sibling", "multi_shutdown_hang_self_sibling_closed"
      raise Busybee::Worker::Shutdown, "replica lag"
    when "multi_claim_closes_polling_sibling_intake"
      sleep 0.3
      raise Busybee::Worker::Shutdown, "replica lag"
    when "crash" then raise NotImplementedError, "poison"
    end
    {}
  end
end)
polling_sibling = %w[multi_claim_closes_polling_sibling_intake multi_term_polling_sibling
                     multi_term_polling_sibling_hung_t1].include?(scenario)
other_mode = scenario.include?("hybrid_sibling") ? :hybrid : :streaming
Object.const_set(:OtherWorker, Class.new(Busybee::Worker) do
  job_type "other"
  worker_mode polling_sibling ? :polling : other_mode
  polling(request_timeout: 200) if polling_sibling
  define_method(:perform) do
    Busybee.logger.info("OTHER PERFORM START")
    sleep({ "multi_shutdown_hang_self_busy_sibling" => 30,
            "multi_stop_requested_hang_slow_sibling" => 2 }.fetch(scenario) { polling_sibling ? 0.5 : 0 })
    {}
  end
end)
if %w[multi_shutdown_hang_self_busy_sibling multi_stop_requested_hang_slow_sibling].include?(scenario)
  feeds["other"] << FaultInjectionGateway.activated_job(type: "other", key: 99)
end
if polling_sibling
  [96, 97].each { |key| feeds["other"] << FaultInjectionGateway.activated_job(type: "other", key: key) }
end

case scenario
when "gateway_error", "multi_stop_requested_hang_self" then feed << :unavailable
when "idle", "second_signal", "polling_long_poll", "hybrid_long_poll", "term_shutdown_hang",
     "stop_requested_hang", "multi_stop_requested_hang", "polling_gateway_stop_requested_hang",
     "stopping_hang_swallowed", "multi_stop_requested_hang_slow_sibling", "multi_term_polling_sibling",
     "multi_term_polling_sibling_hung_t1", "polling_term_not_executed_hang", "multi_polling_term_not_executed_hang",
     "hybrid_closed_not_executed_hang" then nil
else [1, 2, 3].each { |key| feed << FaultInjectionGateway.activated_job(type: "stop_claims", key: key) }
end

Busybee.on_worker_shutdown do |status|
  Busybee.logger.info("STATUS #{status.worker_class.name} reason=#{status.reason}")
end
case scenario
when "second_signal", "stop_requested_hang", "multi_stop_requested_hang", "unhealthy_stop_requested_hang",
     "polling_gateway_stop_requested_hang"
  Busybee.on_worker_stop_requested { sleep 30 }
when "stopping_hang_swallowed" # a hook whose own rescue catches the command's exit, then returns
  Busybee.on_worker_stopping do
    sleep 30
  rescue Exception # rubocop:disable Lint/RescueException
    nil
  end
when "multi_shutdown_hang_self" then Busybee.on_worker_shutdown(worker_class: "StopClaimsWorker") { sleep 30 }
when "multi_shutdown_hang_self_sibling_closed" # the sibling stops first, this one before its cascade
  Busybee.before_perform(worker_class: "StopClaimsWorker") do |_job| # perform then raises a Shutdown
    feeds["other"] << :end
    sibling_stopping.wait(5)
  end
  Busybee.on_worker_stop_requested(worker_class: "OtherWorker") { sibling_stopping.set }
  Busybee.on_worker_stopping(worker_class: "OtherWorker") { sleep 0.6 }
  Busybee.on_worker_shutdown(worker_class: "StopClaimsWorker") { sleep 30 }
when "multi_claim_closes_sibling_intake", "multi_claim_closes_polling_sibling_intake"
  # a job for the sibling arrives as this worker announces its stop
  Busybee.on_worker_stop_requested(worker_class: "StopClaimsWorker") do
    feeds["other"] << FaultInjectionGateway.activated_job(type: "other", key: 98)
    sleep(polling_sibling ? 0.8 : 0.5)
  end
when "multi_term_polling_sibling", "multi_term_polling_sibling_hung_t1" # the polling worker's T1 comes second
  hung = scenario.end_with?("hung_t1") # and no cascade comes to deliver it
  Busybee.on_worker_stop_requested(worker_class: "StopClaimsWorker") { sleep(hung ? 30 : 0.7) }
  Busybee.on_worker_stopping(worker_class: "StopClaimsWorker") { sleep 30 } if hung
when "shutdown_hang", "term_shutdown_hang" then Busybee.on_worker_shutdown { sleep 30 }
when "multi_stop_requested_hang_self" then Busybee.on_worker_stop_requested(worker_class: "OtherWorker") { sleep 30 }
when "multi_stop_requested_hang_slow_sibling"
  Busybee.on_worker_stop_requested(worker_class: "StopClaimsWorker") { sleep 30 }
when "polling_term_not_executed_hang", "multi_polling_term_not_executed_hang", "hybrid_closed_not_executed_hang"
  Busybee.before_perform(worker_class: "StopClaimsWorker") do |job|
    next unless job.key == 1

    feed << :end if mode == :hybrid # the gateway closes the stream as the first job runs
    announced.wait(5)
  end
  Busybee.on_worker_stop_requested(worker_class: "StopClaimsWorker") { announced.set }
  Busybee.on_job_not_executed(worker_class: "StopClaimsWorker") { sleep 30 }
when "handback_slow_matching" # busybee's own work per handback outlasts the deadline; the hook is fast
  Busybee.before_perform { |_job| sleep 0.3 }
  not_executed = proc { |job| Busybee.logger.info("NOT EXECUTED ##{job.key}") }
  Busybee.on_job_not_executed(&not_executed)
  Busybee::Hooks::Filters.singleton_class.prepend(Module.new do
    define_method(:matches?) do |hook, target|
      sleep 0.7 if hook[:callback].equal?(not_executed)
      super(hook, target)
    end
  end)
when "handback_call_hook_hang"
  Busybee.before_perform { |_job| sleep 0.3 }
  Busybee.before_call(rpc: :fail_job) { |_call| sleep 30 }
when "term_pump_handback_mid_perform" # the pump hands job #2 back while the signal's hook still runs
  performing = Concurrent::Event.new
  Busybee.before_perform { |_job| performing.set && Busybee.logger.info("PERFORM START") && sleep(2) }
  Busybee.on_worker_stop_requested { announced.set && sleep(0.5) }
  Busybee.on_job_activated do |job|
    next unless job.key == 2 && performing.wait(5)

    Busybee.logger.info("HOLDING #2") # the signal's trigger: #1 in perform, #2 in hand
    raise Busybee::Worker::Shutdown, "replica lag" if announced.wait(5)
  end
when "multi_claim_closes_starting_streaming_sibling", "multi_claim_closes_starting_hybrid_sibling"
  # the sibling is still starting as this worker's stop begins, and a job for it
  # arrives while that stop is still running
  Busybee.on_worker_started(worker_class: "OtherWorker") { announced.wait(5) }
  Busybee.on_worker_stop_requested(worker_class: "StopClaimsWorker") { announced.set && sleep(0.3) }
  Busybee.on_worker_stopping(worker_class: "StopClaimsWorker") do
    feeds["other"] << FaultInjectionGateway.activated_job(type: "other", key: 50)
    sleep 0.3
  end
when "multi_stop_requested_hang_then_stopping" # the hook that hangs once hangs again
  Busybee.on_worker_stop_requested(worker_class: "StopClaimsWorker") { sleep 30 }
  Busybee.on_worker_stopping(worker_class: "StopClaimsWorker") { Busybee.logger.info("LATE HOOK") && sleep(30) }
  Busybee.on_worker_stop_requested(worker_class: "OtherWorker") { Busybee.logger.info("LATE HOOK") && sleep(30) }
when "multi_shutdown_hang_self_busy_sibling" # and the sibling's own hooks would hang too
  Busybee.on_worker_shutdown(worker_class: "StopClaimsWorker") { sleep 30 }
  Busybee.on_worker_stopping(worker_class: "OtherWorker") { Busybee.logger.info("LATE HOOK") && sleep(30) }
  Busybee.on_job_executed(worker_class: "OtherWorker") { Busybee.logger.info("LATE HOOK") && sleep(30) }
  Busybee.after_perform(worker_class: "OtherWorker") { Busybee.logger.info("LATE HOOK") && sleep(30) }
when "filter_crash" # a bug in busybee's own matching, standing in for one
  broken = proc { |_job| }
  Busybee.on_job_executed(&broken)
  Busybee::Hooks::Filters.singleton_class.prepend(Module.new do
    define_method(:matches?) do |hook, target|
      raise NoMethodError, "matcher bug" if hook[:callback].equal?(broken)

      super(hook, target)
    end
  end)
end
if polling_sibling # the order of the polling worker's own moments
  Busybee.on_worker_stop_requested(worker_class: "OtherWorker") do
    sleep 0.2 unless scenario.end_with?("hung_t1")
    Busybee.logger.info("OTHER STOP REQUESTED DONE")
  end
  Busybee.on_job_not_executed(worker_class: "OtherWorker") do |job|
    Busybee.logger.info("OTHER NOT EXECUTED ##{job.key}")
  end
  Busybee.on_worker_stopping(worker_class: "OtherWorker") { Busybee.logger.info("OTHER STOPPING") }
end
at_exit { Busybee.logger.info("AT_EXIT") }

Busybee.credential_type = :insecure
Busybee.shutdown_wait_timeout = 1000
Busybee.logger = Logger.new($stdout)
workers = multi ? %w[StopClaimsWorker OtherWorker] : %w[StopClaimsWorker]
workers = %w[NoSuchWorker] if scenario == "no_such_worker"
begin
  Busybee::CLI.main(["-a", gateway.address, *workers])
ensure
  feeds.each_value { |queue| queue << :end }
  gateway.stop # a gRPC server still serving at exit segfaults the interpreter's teardown
end
