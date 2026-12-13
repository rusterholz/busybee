# frozen_string_literal: true

# Spawned by spec/busybee/cli/stop_claims_spec.rb. Runs the real CLI once, in
# the scenario named by its argument, against the in-process gateway, logging
# to stdout. "STATUS <Worker> reason=" lines report what on_worker_shutdown received;
# "AT_EXIT" says the process ran its at_exit handlers.
#
# The shared machinery comes first: helpers, handshakes, the gateway, the two
# workers and the jobs queued for them. The scenarios' own hooks follow, family
# by family, and the run itself comes last.
require "logger"

require "busybee"
require "busybee/cli"
require_relative "../support/fault_injection_gateway"

# A line for the spec to wait for or match.
def mark(line) = Busybee.logger.info(line)

def gateway_job(type, key) = FaultInjectionGateway.activated_job(type: type, key: key)

# A hook body past any deadline: the stop's abandonment, the kill or the run's end stops it.
def hang = proc { sleep 30 }

# A hook body that must never run once its stop is abandoned.
def late_hook = proc { mark("LATE HOOK") && sleep(30) }

# Hook bodies for a handshake: one holds its thread (at most 5 s) until the other releases it.
def hold_until(event) = proc { event.wait(5) }
def release(event) = proc { event.set }

# Runs before busybee's own matching of one hook's callback, standing in for that
# work being slow or broken.
def before_matching(callback, &work)
  Busybee::Hooks::Filters.singleton_class.prepend(Module.new do
    define_method(:matches?) do |hook, target|
      work.call if hook[:callback].equal?(callback)
      super(hook, target)
    end
  end)
end

# Sets event once worker_class's runner takes no more jobs: its own stop claimed
# (a signal's first pass), or a sibling's claim closing its intake.
def on_intake_closed(worker_class, event)
  Busybee::Runner.prepend(Module.new do
    %i[stop_intake! close_intake!].each do |name|
      define_method(name) do |**options|
        super(**options).tap { event.set if self.worker_class == worker_class }
      end
    end
  end)
end

scenario = ARGV.fetch(0)
multi = scenario.start_with?("multi_") # OtherWorker runs beside StopClaimsWorker

stop_begun = Concurrent::Event.new # StopClaimsWorker's on_worker_stop_requested has begun
sibling_closed = Concurrent::Event.new # OtherWorker takes no more jobs
sibling_stopping = Concurrent::Event.new # OtherWorker's on_worker_stop_requested has begun
claimer_performing = Concurrent::Event.new # StopClaimsWorker is in a perform
other_performing = Concurrent::Event.new # OtherWorker is in a perform

# The gateway: a job queue per type, which streams send from until :end closes
# them or :unavailable fails them. OtherWorker's polls take what's queued;
# StopClaimsWorker's get one batch or a long poll's empty answer.
gateway = FaultInjectionGateway.new.start
feeds = Hash.new { |all, type| all[type] = Queue.new }
feed = feeds["stop_claims"]
feeds["other"] if multi
batch_hang = scenario.end_with?("not_executed_hang") # a polled batch, its first job outlasting the stop's start
batch_given = Concurrent::AtomicBoolean.new(false)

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
      mark("STREAMED #{request.type} ##{item.key}") # onto a stream still open
    end
  end
end

gateway.on(:activate_jobs) do |request|
  raise GRPC::Unavailable, "gateway went away" if scenario == "polling_gateway_stop_requested_hang"

  if request.type == "other" # whatever is queued as the request arrives, else nothing after the wait
    queued = []
    queued << feeds["other"].pop until feeds["other"].empty?
    next [Busybee::GRPC::ActivateJobsResponse.new(jobs: queued)] if queued.any?

    sleep 0.2 if request.requestTimeout.positive?
    next []
  end

  if batch_hang && batch_given.make_true
    next [Busybee::GRPC::ActivateJobsResponse.new(jobs: [1, 2, 3].map { |key| gateway_job("stop_claims", key) })]
  end
  next [] unless request.requestTimeout.positive? # hybrid's drain asks for none

  mark("LONG POLL OPEN") # a trigger: the request is open for 3 s
  sleep 3
  []
end

# StopClaimsWorker: its mode, and how its perform goes. Some performs are in
# progress as the stop begins, then last a while (the kill or the signal ends the
# 30-second ones); some end the worker by raising.
mode = { "polling_long_poll" => :polling, "hybrid_long_poll" => :hybrid,
         "polling_gateway_stop_requested_hang" => :polling, "polling_term_not_executed_hang" => :polling,
         "multi_polling_term_not_executed_hang" => :polling,
         "hybrid_closed_not_executed_hang" => :hybrid }.fetch(scenario, :streaming)
in_perform_at_stop = %w[slow_perform slow_handback multi_stop_requested_hang_slow_sibling error_after_term]
perform_seconds = { "slow_perform" => 0.5, "slow_handback" => 0.5, "multi_stop_requested_hang_slow_sibling" => 0.5,
                    "second_signal_kill" => 30, "sighup_busy" => 30 }
unhealthy_perform = %w[unhealthy shutdown_hang unhealthy_stop_requested_hang multi_shutdown_hang_self
                       multi_stop_requested_hang_then_stopping multi_shutdown_hang_self_busy_sibling
                       multi_claim_closes_sibling_intake multi_claim_closes_polling_sibling_intake
                       multi_claim_closes_starting_streaming_sibling multi_claim_closes_starting_hybrid_sibling
                       multi_shutdown_hang_self_sibling_closed]

Object.const_set(:StopClaimsWorker, Class.new(Busybee::Worker) do
  job_type "stop_claims"
  worker_mode mode
  polling(request_timeout: 3000) if mode == :polling

  define_method(:perform) do
    claimer_performing.set
    stop_begun.wait(30) if in_perform_at_stop.include?(scenario) # the run's own budget ends a signal never sent
    sleep(perform_seconds.fetch(scenario, 0))
    other_performing.wait(5) if scenario == "multi_claim_closes_polling_sibling_intake"
    raise Busybee::Worker::Shutdown, "replica lag" if unhealthy_perform.include?(scenario)
    raise NotImplementedError, "not here" if scenario == "error_after_term"
    raise NotImplementedError, "poison" if scenario == "crash"

    {}
  end
end)

# OtherWorker, in multi_ scenarios only: its mode, and how its perform goes.
polling_sibling = %w[multi_claim_closes_polling_sibling_intake multi_term_polling_sibling
                     multi_term_polling_sibling_hung_t1].include?(scenario)
slow_sibling = scenario == "multi_stop_requested_hang_slow_sibling"
other_mode = scenario.include?("hybrid_sibling") ? :hybrid : :streaming
other_perform_seconds = { "multi_shutdown_hang_self_busy_sibling" => 30,
                          "multi_stop_requested_hang_slow_sibling" => 1.5 }

Object.const_set(:OtherWorker, Class.new(Busybee::Worker) do
  job_type "other"
  worker_mode polling_sibling ? :polling : other_mode
  polling(request_timeout: 200) if polling_sibling

  define_method(:perform) do
    claimer_performing.wait(5) if slow_sibling # both in perform by this one's START line
    mark("OTHER PERFORM START")
    other_performing.set
    sibling_closed.wait(5) if polling_sibling # in perform until its intake closes
    stop_begun.wait(5) if slow_sibling # in perform as the stop begins
    sleep(other_perform_seconds.fetch(scenario, 0))
    {}
  end
end)
on_intake_closed(OtherWorker, sibling_closed) if polling_sibling

# The jobs queued before the run. StopClaimsWorker gets #1 to #3 unless its
# scenario wants none, one, or a stream that fails at once.
idle = %w[idle second_signal polling_long_poll hybrid_long_poll term_shutdown_hang stop_requested_hang
          multi_stop_requested_hang polling_gateway_stop_requested_hang stopping_hang_swallowed
          multi_term_polling_sibling multi_term_polling_sibling_hung_t1 polling_term_not_executed_hang
          multi_polling_term_not_executed_hang hybrid_closed_not_executed_hang]
case scenario
when "gateway_error", "multi_stop_requested_hang_self" then feed << :unavailable
when *idle then nil
when "multi_stop_requested_hang_slow_sibling" then feed << gateway_job("stop_claims", 1)
else [1, 2, 3].each { |key| feed << gateway_job("stop_claims", key) }
end
feeds["other"] << gateway_job("other", 99) if other_perform_seconds.key?(scenario)
[96, 97].each { |key| feeds["other"] << gateway_job("other", key) } if polling_sibling

# Every scenario's hooks, registered first so each fires ahead of any scenario's
# slow or hung one.
Busybee.on_worker_shutdown { |status| mark("STATUS #{status.worker_class.name} reason=#{status.reason}") }
Busybee.on_worker_stop_requested(worker_class: "StopClaimsWorker", &release(stop_begun))
at_exit { mark("AT_EXIT") }

# Stops that outlive their deadline: each hangs a hook past the 1-second
# shutdown_wait_timeout, so the driver sees the stop abandoned and the process
# exit. second_signal hangs one too, for its second signal to land in.
case scenario
when "second_signal", "stop_requested_hang", "multi_stop_requested_hang", "unhealthy_stop_requested_hang",
     "polling_gateway_stop_requested_hang"
  Busybee.on_worker_stop_requested(&hang)
when "multi_stop_requested_hang_self" then Busybee.on_worker_stop_requested(worker_class: "OtherWorker", &hang)
when "multi_stop_requested_hang_slow_sibling"
  Busybee.on_worker_stop_requested(worker_class: "StopClaimsWorker", &hang)
when "multi_stop_requested_hang_then_stopping" # the hook that hangs once hangs again
  Busybee.on_worker_stop_requested(worker_class: "StopClaimsWorker", &hang)
  Busybee.on_worker_stopping(worker_class: "StopClaimsWorker", &late_hook)
  Busybee.on_worker_stop_requested(worker_class: "OtherWorker", &late_hook)
when "stopping_hang_swallowed" # a hook whose own rescue catches the command's exit, then returns
  Busybee.on_worker_stopping do
    sleep 30
  rescue Exception # rubocop:disable Lint/RescueException
    nil
  end
when "shutdown_hang", "term_shutdown_hang" then Busybee.on_worker_shutdown(&hang)
when "multi_shutdown_hang_self" then Busybee.on_worker_shutdown(worker_class: "StopClaimsWorker", &hang)
when "multi_shutdown_hang_self_busy_sibling" # and the sibling's own hooks would hang too
  Busybee.on_worker_shutdown(worker_class: "StopClaimsWorker", &hang)
  Busybee.on_worker_stopping(worker_class: "OtherWorker", &late_hook)
  Busybee.on_job_executed(worker_class: "OtherWorker", &late_hook)
  Busybee.after_perform(worker_class: "OtherWorker", &late_hook)
when "multi_shutdown_hang_self_sibling_closed" # the sibling stops first, this one before its cascade
  Busybee.before_perform(worker_class: "StopClaimsWorker") do |_job| # perform then raises a Shutdown
    feeds["other"] << :end
    sibling_stopping.wait(5)
  end
  Busybee.on_worker_stop_requested(worker_class: "OtherWorker", &release(sibling_stopping))
  Busybee.on_worker_stopping(worker_class: "OtherWorker") { sleep 0.6 }
  Busybee.on_worker_shutdown(worker_class: "StopClaimsWorker", &hang)
end

# Handbacks while a stop runs: the driver signals with job #1 in perform and the
# rest in hand, and sees which go back, when, and what a hang in one costs.
case scenario
when "polling_term_not_executed_hang", "multi_polling_term_not_executed_hang", "hybrid_closed_not_executed_hang"
  Busybee.before_perform(worker_class: "StopClaimsWorker") do |job|
    next unless job.key == 1

    feed << :end if mode == :hybrid # the gateway closes the stream as the first job runs
    stop_begun.wait(5)
  end
  Busybee.on_job_not_executed(worker_class: "StopClaimsWorker", &hang)
when "handback_slow_matching" # busybee's own work per handback outlasts the deadline; the hook is fast
  Busybee.before_perform(&hold_until(stop_begun)) # #1 in perform as the stop begins, #2 and #3 go back
  not_executed = proc { |job| mark("NOT EXECUTED ##{job.key}") }
  Busybee.on_job_not_executed(&not_executed)
  before_matching(not_executed) { sleep 0.7 }
when "handback_call_hook_hang"
  Busybee.before_perform(&hold_until(stop_begun))
  Busybee.before_call(rpc: :fail_job, &hang)
when "term_pump_handback_mid_perform" # the pump hands job #2 back while the signal's hook still runs
  performing = Concurrent::Event.new
  Busybee.before_perform do |_job| # past the deadline from when the stop begins
    performing.set && mark("PERFORM START")
    stop_begun.wait(5) && sleep(1.5)
  end
  Busybee.on_worker_stop_requested { sleep 0.5 }
  Busybee.on_job_activated do |job|
    next unless job.key == 2 && performing.wait(5)

    mark("HOLDING #2") # the signal's trigger: #1 in perform, #2 in hand
    raise Busybee::Worker::Shutdown, "replica lag" if stop_begun.wait(5)
  end
end

# One worker's stop reaching the other's intake: the driver sees whether a job
# for OtherWorker arriving mid-stop runs, and the order of a polling sibling's
# own moments.
case scenario
when "multi_claim_closes_sibling_intake", "multi_claim_closes_polling_sibling_intake"
  # a job for the sibling arrives as this worker announces its stop
  Busybee.on_worker_stop_requested(worker_class: "StopClaimsWorker") do
    feeds["other"] << gateway_job("other", 98)
    sleep(polling_sibling ? 0.8 : 0.5)
  end
when "multi_term_polling_sibling", "multi_term_polling_sibling_hung_t1" # the polling worker's T1 comes second
  hung = scenario.end_with?("hung_t1") # and no cascade comes to deliver it
  Busybee.on_worker_stop_requested(worker_class: "StopClaimsWorker") { sleep(hung ? 30 : 0.7) }
  Busybee.on_worker_stopping(worker_class: "StopClaimsWorker", &hang) if hung
when "multi_claim_closes_starting_streaming_sibling", "multi_claim_closes_starting_hybrid_sibling"
  # the sibling is still starting as this worker's stop begins, and a job for it
  # arrives while that stop is still running
  Busybee.on_worker_started(worker_class: "OtherWorker", &hold_until(stop_begun))
  Busybee.on_worker_stop_requested(worker_class: "StopClaimsWorker") { sleep 0.3 }
  Busybee.on_worker_stopping(worker_class: "StopClaimsWorker") do
    feeds["other"] << gateway_job("other", 50)
    sleep 0.3
  end
end
if polling_sibling
  Busybee.on_worker_stop_requested(worker_class: "OtherWorker") do
    sleep 0.2 unless scenario.end_with?("hung_t1")
    mark("OTHER STOP REQUESTED DONE")
  end
  Busybee.on_job_not_executed(worker_class: "OtherWorker") { |job| mark("OTHER NOT EXECUTED ##{job.key}") }
  Busybee.on_worker_stopping(worker_class: "OtherWorker") { mark("OTHER STOPPING") }
end

# A bug in busybee's own hook matching, standing in for one: the driver sees
# the crash it causes.
if scenario == "filter_crash"
  broken = proc { |_job| }
  Busybee.on_job_executed(&broken)
  before_matching(broken) { raise NoMethodError, "matcher bug" }
end

Busybee.credential_type = :insecure
Busybee.shutdown_wait_timeout = scenario == "second_signal" ? 10_000 : 1000 # a late second signal still meets the stop
Busybee.logger = Logger.new($stdout)
workers = multi ? %w[StopClaimsWorker OtherWorker] : %w[StopClaimsWorker]
workers = %w[NoSuchWorker] if scenario == "no_such_worker"
begin
  Busybee::CLI.main(["-a", gateway.address, *workers])
ensure
  feeds.each_value { |queue| queue << :end }
  gateway.stop # a gRPC server still serving at exit segfaults the interpreter's teardown
end
