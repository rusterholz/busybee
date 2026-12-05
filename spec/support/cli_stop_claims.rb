# frozen_string_literal: true

require "open3"
require "rbconfig"
require "time"

# Runs spec/fixtures/cli_stop_claims.rb, the real CLI in one scenario, as a
# process of its own: waits for a log line, sends signals, and times the exit.
module CliStopClaims
  FIXTURE = File.expand_path("../fixtures/cli_stop_claims.rb", __dir__)

  # seconds count from the first signal; with no signal, from the trigger line,
  # or from the spawn when there is none.
  Run = Struct.new(:output, :status, :seconds) do
    def exit_status = status&.exitstatus
    def lines(pattern) = output.lines.grep(pattern).map { |line| line[pattern] }
    def busybee_lines = lines(/\[busybee\] .*/)
    def stopping_reasons = lines(/(?<=\[busybee\] Stopping StopClaimsWorker \()\w+/)
    def stopped_reasons = lines(/(?<=\[busybee\] Stopped StopClaimsWorker \()\w+/)
    def hook_reasons = lines(/(?<=STATUS StopClaimsWorker reason=)\w+/)

    # Seconds between the first lines matching each pattern, by the process's
    # own log timestamps, so a loaded machine's slow boot or exit doesn't count.
    def seconds_between(from, to)
      stamps = [from, to].map { |pattern| output.lines.grep(pattern).first&.[](/(?<=\[)\S+(?= #)/) }
      return nil unless stamps.all?

      Time.iso8601(stamps.last) - Time.iso8601(stamps.first)
    end
  end

  module_function

  # @param signals [Array<Array(Numeric, String)>, Array<Array(Regexp, String)>] [seconds to wait, or a line to
  #   wait for, signal] pairs, sent in order
  def run(scenario, trigger, signals, timeout: 15)
    Open3.popen2e({ "BUSYBEE_SKIP_RAILS" => "1" }, RbConfig.ruby, FIXTURE, scenario) do |stdin, output, waiter|
      stdin.close
      collected, lines, reader = read(output)
      started = start(waiter.pid, lines, trigger, signals, timeout)
      status = finish(waiter, timeout)
      reader.join(5)
      collected << "(no output)\n" if collected.empty? # an empty failure message crashes RSpec's report
      Run.new(collected, status, now - started)
    end
  end

  # The moment timing starts: the first signal, else the trigger line, else now.
  def start(pid, lines, trigger, signals, timeout)
    return now unless trigger.nil? || await(lines, trigger, timeout)

    signals.any? ? signal(pid, signals, lines, timeout) : now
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

  # Returns the moment of the first signal. A process already gone gets no more,
  # and its run reports what it printed.
  def signal(pid, signals, lines, timeout)
    first = nil
    signals.each do |delay, name|
      delay.is_a?(Regexp) ? await(lines, delay, timeout) : sleep(delay)
      first ||= now
      Process.kill(name, pid)
    end
    first
  rescue Errno::ESRCH
    first
  end

  def finish(waiter, timeout)
    status = waiter.join(timeout)&.value
    Process.kill("KILL", waiter.pid) unless status
    status
  rescue Errno::ESRCH # it exited just past the timeout
    waiter.value
  end

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
end
