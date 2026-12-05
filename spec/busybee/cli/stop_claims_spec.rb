# frozen_string_literal: true

# operating.md § Exit Status and § Shutting Down, run as real processes
# (CliStopClaims): the exit status, the log, and how long a stop takes, per way
# of stopping.
RSpec.describe "the busybee command stopping" do # rubocop:disable RSpec/DescribeClass
  # name => [fixture scenario, line to wait for, [[seconds or a line to wait for, signal], ...]]
  def self.scenarios
    started = /Started StopClaimsWorker/
    activated = /Activated stop_claims job #3/
    {
      sigterm: ["idle", started, [[0, "TERM"]]],
      sigint: ["idle", started, [[0, "INT"]]],
      sigquit: ["idle", started, [[0, "QUIT"]]],
      sighup: ["sighup_busy", activated, [[0.1, "HUP"]]],
      slow_perform: ["slow_perform", activated, [[0.1, "TERM"]]],
      error_after_term: ["error_after_term", activated, [[0.1, "TERM"]]],
      unhealthy: ["unhealthy", started, []],
      crash: ["crash", started, []],
      filter_crash: ["filter_crash", started, []],
      gateway_error: ["gateway_error", started, []],
      no_such_worker: ["no_such_worker", nil, []],
      second_signal: ["second_signal", started, [[0, "TERM"], [/Stopping StopClaimsWorker/, "TERM"]]],
      second_signal_kill: ["second_signal_kill", activated, [[0.1, "TERM"], [/Stopping StopClaimsWorker/, "TERM"]]],
      polling_long_poll: ["polling_long_poll", /LONG POLL OPEN/, [[0, "TERM"]]],
      hybrid_long_poll: ["hybrid_long_poll", started, [[0.5, "TERM"]]],
      slow_handback: ["slow_handback", activated, [[0.1, "TERM"]]]
    }.merge(multi_scenarios, overrun_scenarios(started), handback_scenarios)
  end

  def self.multi_scenarios
    %i[multi_claim_closes_sibling_intake multi_claim_closes_polling_sibling_intake].to_h do |name|
      [name, [name.to_s, /Started OtherWorker/, []]]
    end.merge(%i[multi_term_polling_sibling multi_term_polling_sibling_hung_t1].to_h do |name|
      [name, [name.to_s, /OTHER PERFORM START/, [[0.1, "TERM"]]]]
    end).merge(%w[streaming hybrid].to_h do |mode|
      name = "multi_claim_closes_starting_#{mode}_sibling"
      [name.to_sym, [name, /Started StopClaimsWorker/, []]]
    end)
  end

  # Handbacks while a stop runs; those ending _hang hang a hook in one.
  def self.handback_scenarios
    first_job = /Activated stop_claims job #1/
    activated = /Activated stop_claims job #3/
    {
      handback_slow_matching: ["handback_slow_matching", activated, [[0.1, "TERM"]]],
      handback_call_hook_hang: ["handback_call_hook_hang", activated, [[0.1, "TERM"]]],
      term_pump_handback_mid_perform: ["term_pump_handback_mid_perform", /HOLDING #2/, [[0, "TERM"]]],
      polling_term_not_executed_hang: ["polling_term_not_executed_hang", first_job, [[0, "TERM"]]],
      multi_polling_term_not_executed_hang: ["multi_polling_term_not_executed_hang", first_job, [[0, "TERM"]]],
      hybrid_closed_not_executed_hang: ["hybrid_closed_not_executed_hang", /Stopping StopClaimsWorker/, []]
    }
  end

  # Each hangs a hook past the fixture's 1-second shutdown_wait_timeout. A
  # stop nobody signaled is timed from its Stopping line, not the spawn.
  def self.overrun_scenarios(started)
    stopping = /Stopping StopClaimsWorker/
    {
      shutdown_hang: ["shutdown_hang", stopping, []],
      term_shutdown_hang: ["term_shutdown_hang", started, [[0, "TERM"]]],
      stop_requested_hang: ["stop_requested_hang", started, [[0, "TERM"]]],
      multi_stop_requested_hang: ["multi_stop_requested_hang", /Started OtherWorker/, [[0.2, "TERM"]]],
      multi_stop_requested_hang_self: ["multi_stop_requested_hang_self", stopping, []],
      unhealthy_stop_requested_hang: ["unhealthy_stop_requested_hang", stopping, []],
      polling_gateway_stop_requested_hang: ["polling_gateway_stop_requested_hang", stopping, []],
      multi_shutdown_hang_self: ["multi_shutdown_hang_self", stopping, []],
      multi_stop_requested_hang_then_stopping: ["multi_stop_requested_hang_then_stopping", stopping, []],
      multi_shutdown_hang_self_busy_sibling: ["multi_shutdown_hang_self_busy_sibling", stopping, []],
      multi_shutdown_hang_self_sibling_closed: ["multi_shutdown_hang_self_sibling_closed", stopping, []],
      multi_stop_requested_hang_slow_sibling: ["multi_stop_requested_hang_slow_sibling", /OTHER PERFORM START/,
                                               [[0.1, "TERM"]]],
      stopping_hang_swallowed: ["stopping_hang_swallowed", started, [[0, "TERM"]]]
    }
  end

  # One process per scenario, up to 12 at once, all on first use: booting each
  # costs more than its scenario, and a machine running several suites at once
  # still gives each its timing. A hang is killed 8 seconds after its trigger
  # line, not the default 15; a trigger keeps a slow boot out of that budget.
  def self.runs
    slots = Concurrent::Semaphore.new(12)
    @runs ||= scenarios.transform_values do |args|
      Thread.new do
        slots.acquire
        CliStopClaims.run(*args, timeout: 8)
      ensure
        slots.release
      end
    end.transform_values(&:value)
  end

  top = self # not self.class: each nested group would boot its own set
  define_method(:run_of) { |name| top.runs.fetch(name) }
  define_method(:scenario_names) { top.scenarios.keys }

  describe "exit status 0" do
    %i[sigterm sigint sigquit].each do |name|
      it "follows a graceful stop on #{name.to_s.delete_prefix('sig').upcase}" do
        run = run_of(name)

        expect([run.exit_status, run.stopped_reasons]).to eq([0, [name.to_s]]), run.output
      end
    end
  end

  describe "exit status 1" do
    { unhealthy: "replica lag (Busybee::Worker::Shutdown)", crash: "poison (NotImplementedError)",
      gateway_error: "(Busybee::GRPC::Error)" }.each do |name, error|
      it "follows a worker stopped as #{name}, with the error and its backtrace on stderr" do
        run = run_of(name)

        aggregate_failures do
          expect([run.exit_status, run.stopped_reasons]).to eq([1, [name.to_s]]), run.output
          expect(run.output).to match(/^\S+:\d+:in .*#{Regexp.escape(error)}$/)
        end
      end
    end

    it "follows a fault in busybee's own filter matching, a crash with the error and its backtrace on stderr" do
      run = run_of(:filter_crash)

      aggregate_failures do
        expect([run.exit_status, run.stopped_reasons, run.hook_reasons]).to eq([1, ["crash"], ["crash"]]), run.output
        expect(run.output).to match(/^\S+cli_stop_claims\.rb:\d+:in .*matcher bug \(NoMethodError\)$/)
        expect(run.output).to match(%r{^\s+from \S+busybee/hooks\.rb:\d+:in })
      end
    end

    it "follows an error other than a StandardError from perform during a graceful stop, keeping the signal's reason" do
      run = run_of(:error_after_term)

      aggregate_failures do
        expect([run.exit_status, run.stopped_reasons]).to eq([1, ["sigterm"]]), run.output
        expect(run.output).to include("not here (NotImplementedError)")
      end
    end

    it "follows a second termination signal" do
      expect(run_of(:second_signal).exit_status).to eq(1), run_of(:second_signal).output
    end

    it "follows a worker class that can't be found" do
      expect(run_of(:no_such_worker).exit_status).to eq(1), run_of(:no_such_worker).output
    end
  end

  describe "the stop reason" do
    # A forced exit may end the process before either line, or the hook, says anything.
    it "is the same in the Stopping and Stopped lines as in on_worker_shutdown, wherever they appear" do
      reasons = scenario_names.to_h do |name|
        run = run_of(name)
        [name, (run.stopping_reasons + run.stopped_reasons + run.hook_reasons).uniq]
      end

      aggregate_failures do
        expect(reasons.reject { |_name, seen| seen.size == 1 }.keys).to eq(%i[no_such_worker])
        expect(reasons.fetch(:no_such_worker)).to eq([])
      end
    end
  end

  describe "a graceful stop" do
    it "finishes the perform in progress, hands back the jobs not started, and exits 0" do
      run = run_of(:slow_perform)

      aggregate_failures do
        expect(run.exit_status).to eq(0), run.output
        expect(run.busybee_lines.grep(/Completed|Handed back/)).
          to eq(["[busybee] Completed stop_claims job #1",
                 "[busybee] Handed back stop_claims job #2, StopClaimsWorker shutting down (sigterm)",
                 "[busybee] Handed back stop_claims job #3, StopClaimsWorker shutting down (sigterm)"])
      end
    end

    it "waits out a polling worker's open request for jobs" do
      run = run_of(:polling_long_poll)
      open_for = run.seconds_between(/LONG POLL OPEN/, /Stopped StopClaimsWorker/) # the request lasts 3 s

      expect([run.exit_status, open_for]).to match([0, be > 2.9]), run.output
    end

    it "doesn't wait on a hybrid worker's open request" do
      run = run_of(:hybrid_long_poll)

      expect([run.exit_status, run.seconds_between(/Stopping/, /Stopped/)]).to match([0, be < 2]), run.output
    end

    it "finishes one worker's perform in progress while another's on_worker_stop_requested hangs" do
      run = run_of(:multi_stop_requested_hang_slow_sibling)

      aggregate_failures do
        expect(run.exit_status).to eq(0), run.output
        expect(run.busybee_lines).to include("[busybee] Completed other job #99",
                                             "[busybee] Stopped OtherWorker (sigterm)")
      end
    end

    it "finishes the perform in progress past the deadline when a job activated beside it stops the worker" do
      run = run_of(:term_pump_handback_mid_perform)

      aggregate_failures do
        expect(run.exit_status).to eq(0), run.output
        expect(run.busybee_lines.grep(/Completed|Handed back|Abandoning/)).
          to eq(["[busybee] Handed back stop_claims job #2, StopClaimsWorker shutting down (sigterm)",
                 "[busybee] Completed stop_claims job #1"]), run.output
      end
    end

    it "is lengthened by each handback the gateway is slow to answer" do
      run = run_of(:slow_handback)

      expect([run.exit_status, run.busybee_lines.grep(/Handed back/).size, run.seconds]).to match([0, 2, be > 2]),
                                                                                            run.output
    end
  end

  describe "a multi-worker process" do
    { multi_term_polling_sibling: [0, "a termination signal"],
      multi_claim_closes_polling_sibling_intake: [1, "another worker's own stop"] }.each do |name, (status, cause)|
      it "fires a polling worker's on_worker_stop_requested before handing back its batch, on #{cause}" do
        run = run_of(name)
        order = run.lines(/OTHER (STOP REQUESTED DONE|NOT EXECUTED #97)/)

        expect([run.exit_status, order]).to eq([status, ["OTHER STOP REQUESTED DONE", "OTHER NOT EXECUTED #97"]]),
                                            run.output
      end
    end

    it "lets a worker whose turn is stuck behind another's hung on_worker_stop_requested fire its own, then the rest" do
      run = run_of(:multi_term_polling_sibling_hung_t1)
      moments = /OTHER (STOP REQUESTED DONE|NOT EXECUTED #97|STOPPING)|STATUS OtherWorker reason=sigterm/

      expect([run.exit_status, run.lines(moments)]).
        to eq([0, ["OTHER STOP REQUESTED DONE", "OTHER NOT EXECUTED #97", "OTHER STOPPING",
                   "STATUS OtherWorker reason=sigterm"]]), run.output
    end

    it "stops the other workers taking jobs once one worker's own stop begins, before its hooks run" do
      run = run_of(:multi_claim_closes_sibling_intake)

      aggregate_failures do
        expect(run.exit_status).to eq(1), run.output
        expect(run.output).not_to match(/Activated other job #98|OTHER PERFORM START/)
        expect(run.busybee_lines).to include("[busybee] Stopped OtherWorker (unhealthy)")
      end
    end

    %w[streaming hybrid].each do |mode|
      it "closes a #{mode} worker's job stream that opens after another worker's own stop has begun" do
        run = run_of(:"multi_claim_closes_starting_#{mode}_sibling")

        aggregate_failures do
          expect(run.exit_status).to eq(1), run.output
          expect(run.output).not_to include("STREAMED other #50")
          expect(run.busybee_lines).to include("[busybee] Stopped OtherWorker (unhealthy)")
        end
      end
    end

    it "lets a polling worker finish its perform, then hand back the rest of its batch with the stop's reason" do
      run = run_of(:multi_claim_closes_polling_sibling_intake)

      aggregate_failures do
        expect(run.exit_status).to eq(1), run.output
        expect(run.busybee_lines.grep(/other job/)).
          to eq(["[busybee] Activated other job #96", "[busybee] Completed other job #96",
                 "[busybee] Activated other job #97",
                 "[busybee] Handed back other job #97, OtherWorker shutting down (unhealthy)"])
      end
    end
  end

  # shutdown_wait_timeout is 1 second in the fixture; each hung hook sleeps 30.
  describe "a stop that outlives its deadline" do
    def abandoned(run) = run.lines(/Abandoning \w+'s stop \(\w+\) after \d+ ms(, still in [\w ]+)?$/)

    {
      shutdown_hang: [1, "StopClaimsWorker", "unhealthy", "on_worker_shutdown"],
      term_shutdown_hang: [0, "StopClaimsWorker", "sigterm", "on_worker_shutdown"],
      stop_requested_hang: [0, "StopClaimsWorker", "sigterm", "on_worker_stop_requested"],
      multi_stop_requested_hang: [0, "StopClaimsWorker", "sigterm", "on_worker_stop_requested"],
      multi_stop_requested_hang_self: [1, "OtherWorker", "gateway_error", "on_worker_stop_requested"],
      unhealthy_stop_requested_hang: [1, "StopClaimsWorker", "unhealthy", "on_worker_stop_requested"],
      polling_gateway_stop_requested_hang: [1, "StopClaimsWorker", "gateway_error", "on_worker_stop_requested"],
      multi_shutdown_hang_self: [1, "StopClaimsWorker", "unhealthy", "on_worker_shutdown"],
      multi_stop_requested_hang_then_stopping: [1, "StopClaimsWorker", "unhealthy", "on_worker_stop_requested"],
      multi_shutdown_hang_self_busy_sibling: [1, "StopClaimsWorker", "unhealthy", "on_worker_shutdown"],
      multi_shutdown_hang_self_sibling_closed: [1, "StopClaimsWorker", "unhealthy", "on_worker_shutdown"],
      stopping_hang_swallowed: [0, "StopClaimsWorker", "sigterm", "on_worker_stopping"],
      polling_term_not_executed_hang: [0, "StopClaimsWorker", "sigterm", "handing back jobs"],
      multi_polling_term_not_executed_hang: [0, "StopClaimsWorker", "sigterm", "handing back jobs"],
      hybrid_closed_not_executed_hang: [0, "StopClaimsWorker", "gateway_closed", "handing back jobs"],
      handback_call_hook_hang: [0, "StopClaimsWorker", "sigterm", "handing back jobs"]
    }.each do |name, (status, worker, reason, moment)|
      it "ends within it (#{name}), exiting #{status} by its reason, running at_exit, and saying what it left" do
        run = run_of(name)

        aggregate_failures do
          own_stop = run.seconds_between(/Stopping #{worker} /, /Abandoning/) # a deadline is 1.5 s with grace
          expect([run.exit_status, own_stop]).to match([status, be < 2.3]), run.output
          expect([run.seconds_between(/Abandoning/, /AT_EXIT/), run.seconds]).to match([be < 0.5, be < 6]), run.output
          line = /\AAbandoning #{worker}'s stop \(#{reason}\) after \d+ ms, still in #{moment}\z/
          expect(abandoned(run)).to include(line), run.output
          expect(run.output).not_to include("Exiting process immediately")
        end
      end
    end

    it "runs no more of a stop it abandons on the worker's own thread" do
      run = run_of(:unhealthy_stop_requested_hang)

      expect(run.busybee_lines.grep(/Stopped|Handed back/) + run.hook_reasons).to eq([]), run.output
    end

    %i[multi_stop_requested_hang_then_stopping multi_shutdown_hang_self_busy_sibling
       stopping_hang_swallowed polling_term_not_executed_hang].each do |name|
      it "runs no more of any worker's stop, nor job hooks, once it gives up (#{name})" do
        run = run_of(name)
        after = run.output.lines.drop_while { |line| !line.include?("Abandoning") }

        expect(after.grep(/LATE HOOK|STATUS|\[busybee\] (Stopp|Handed back|Failed to hand)/)).to eq([]), run.output
      end
    end

    it "keeps the error the stop was ending on, with its backtrace, on stderr" do
      expect(run_of(:shutdown_hang).output).to match(/^\S+:\d+:in .*replica lag \(Busybee::Worker::Shutdown\)$/)
    end

    it "doesn't count the time handbacks take" do
      expect(abandoned(run_of(:slow_handback))).to eq([])
    end

    it "doesn't count busybee's own work handing jobs back, only the hooks'" do
      run = run_of(:handback_slow_matching)

      aggregate_failures do
        expect([run.exit_status, abandoned(run)]).to eq([0, []]), run.output
        expect(run.lines(/NOT EXECUTED #\d/)).to eq(["NOT EXECUTED #2", "NOT EXECUTED #3"])
        expect(run.busybee_lines).to include("[busybee] Stopped StopClaimsWorker (sigterm)")
      end
    end
  end

  describe "a signal busybee doesn't handle" do
    it "ends the process by that signal, handing nothing back" do
      run = run_of(:sighup)

      aggregate_failures do
        expect(run.status&.termsig).to eq(Signal.list.fetch("HUP")), run.output
        expect(run.busybee_lines.grep(/Handed back/)).to eq([])
      end
    end
  end

  describe "a forced stop" do
    it "exits 1 without handing anything back, logging the buffered jobs it discards" do
      run = run_of(:second_signal_kill)

      aggregate_failures do
        expect(run.exit_status).to eq(1), run.output
        expect(run.busybee_lines.grep(/Handed back|Discarding/)).
          to eq(["[busybee] Discarding 2 buffered job(s) on kill! of StopClaimsWorker"]), run.output
      end
    end
  end
end
