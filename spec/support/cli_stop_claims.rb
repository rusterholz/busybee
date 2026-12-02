# frozen_string_literal: true

require "open3"
require "rbconfig"

# Runs spec/fixtures/cli_stop_claims.rb, the real CLI in one scenario, as a
# process of its own: waits for a log line, sends signals, and times the exit.
module CliStopClaims
  FIXTURE = File.expand_path("../fixtures/cli_stop_claims.rb", __dir__)

  # seconds count from the first signal, or from the spawn when none is sent.
  Run = Struct.new(:output, :status, :seconds) do
    def exit_status = status&.exitstatus
    def lines(pattern) = output.lines.grep(pattern).map { |line| line[pattern] }
    def busybee_lines = lines(/\[busybee\] .*/)
    def stopping_reasons = lines(/(?<=\[busybee\] Stopping StopClaimsWorker \()\w+/)
    def stopped_reasons = lines(/(?<=\[busybee\] Stopped StopClaimsWorker \()\w+/)
    def hook_reasons = lines(/(?<=STATUS reason=)\w+/)
  end

  module_function

  # @param signals [Array<Array(Numeric, String)>] [seconds to wait, signal] pairs, sent in order
  def run(scenario, trigger, signals, timeout: 15)
    Open3.popen2e({ "BUSYBEE_SKIP_RAILS" => "1" }, RbConfig.ruby, FIXTURE, scenario) do |stdin, output, waiter|
      stdin.close
      collected, lines, reader = read(output)
      started = now
      started = signal(waiter.pid, signals) if signals.any? && await(lines, trigger, timeout)
      status = finish(waiter, timeout)
      reader.join(5)
      Run.new(collected, status, now - started)
    end
  end

  # Everything the process prints, and each line as it arrives, for await.
  def read(output)
    collected = +""
    lines = Queue.new
    [collected, lines, Thread.new { output.each_line { |line| (collected << line) && (lines << line) } }]
  end

  def await(lines, trigger, timeout)
    return true unless trigger

    while (line = lines.pop(timeout: timeout))
      return true if line.match?(trigger)
    end
  end

  # Returns the moment of the first signal.
  def signal(pid, signals)
    first = nil
    signals.each do |delay, name|
      sleep delay
      first ||= now
      Process.kill(name, pid)
    end
    first
  end

  def finish(waiter, timeout)
    status = waiter.join(timeout)&.value
    Process.kill("KILL", waiter.pid) unless status
    status
  end

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
end
