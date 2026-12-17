# frozen_string_literal: true

require "fileutils"
require "tmpdir"

RSpec.describe "the busybee command with a config file it can't use", :busybee_command, :gateway do # rubocop:disable RSpec/DescribeClass
  let(:dir) { File.realpath(Dir.mktmpdir) }

  after { FileUtils.rm_rf(dir) }

  def run_with_config(yaml)
    File.write(File.join(dir, "busybee.yml"), yaml)
    run_busybee("--config", "busybee.yml", "-a", gateway.address, chdir: dir, env: BusybeeCommand::WITHOUT_RAILS)
  end

  def failure_line(error) = "[busybee] Failed to load config file busybee.yml (#{error})"

  {
    "a value its setting refuses" => [
      "workers:\n  - LoggingStreamWorker:\n      job_timeout: 30 seconds\n",
      "ArgumentError: LoggingStreamWorker: job_timeout accepts a number, ActiveSupport::Duration, or numeric " \
      'String, got non-numeric String "30 seconds"'
    ],
    "an unknown key" => [
      "max_job: 5\nworkers:\n  - LoggingStreamWorker\n",
      "ArgumentError: Unrecognized YAML key: max_job. Valid keys: #{Busybee::RuntimeConfig::VALID_YAML_KEYS.join(', ')}"
    ],
    "a workers key that isn't a list" => [
      "workers: 5\n", "ArgumentError: workers must be a list of worker class names, got Integer"
    ],
    "a worker_mode it doesn't know" => [
      "workers:\n  - LoggingStreamWorker:\n      worker_mode: pumping\n",
      "ArgumentError: LoggingStreamWorker: Invalid worker mode: \"pumping\". Valid: :polling, :streaming, :hybrid"
    ],
    "a shutdown_wait_timeout its setting refuses" => [
      "shutdown_wait_timeout: soon\nworkers:\n  - LoggingStreamWorker\n",
      "ArgumentError: shutdown_wait_timeout accepts a number, ActiveSupport::Duration, or numeric String, " \
      'got non-numeric String "soon"'
    ]
  }.each do |what, (yaml, error)|
    it "exits 1 on #{what}, logging why on stdout and the backtrace on stderr" do
      result = run_with_config(yaml)

      expect(result.status&.exitstatus).to eq(1), describe_exit(result)
      expect(messages(result.stdout)).to eq([failure_line(error)])
      expect(result.stderr).to include("(ArgumentError)")
    end
  end

  it "exits 1 on a config file that isn't there, logging why" do
    result = run_busybee("--config", "busybee.yml", "-a", gateway.address, chdir: dir,
                                                                           env: BusybeeCommand::WITHOUT_RAILS)

    expect(result.status&.exitstatus).to eq(1), describe_exit(result)
    expect(messages(result.stdout)).to eq([failure_line("Errno::ENOENT: No such file or directory @ rb_sysopen - " \
                                                        "busybee.yml")])
    expect(result.stderr).to include("(Errno::ENOENT)")
  end

  it "exits 1 on ERB that isn't valid Ruby, logging why" do
    result = run_with_config("max_jobs: <%= 1 + %>\nworkers:\n  - LoggingStreamWorker\n")

    expect(result.status&.exitstatus).to eq(1), describe_exit(result)
    expect(messages(result.stdout)).to contain_exactly(start_with(failure_line("SyntaxError: ")[0..-2]))
    expect(result.stderr).to include("(SyntaxError)")
  end

  it "runs with no config file at all, from its flags and the workers it's given" do
    result = run_command_to_completion(chdir: dir, env: BusybeeCommand::WITHOUT_RAILS)

    expect(Dir.children(dir)).to be_empty
    expect(result.status&.exitstatus).to eq(0), describe_exit(result)
    expect(messages(result.stdout)).to eq(worker_messages)
  end

  it "exits 1 on YAML that doesn't parse, logging why" do
    result = run_with_config("workers: [LoggingStreamWorker\n")

    expect(result.status&.exitstatus).to eq(1), describe_exit(result)
    expect(messages(result.stdout)).to contain_exactly(start_with(failure_line("Psych::SyntaxError: ")[0..-2]))
    expect(result.stderr).to include("(Psych::SyntaxError)")
  end

  {
    ["-l", "xml"] => "[busybee] Failed to apply --log-format (ArgumentError: log_format must be one of :text, :json, " \
                     "got \"xml\")",
    ["-m", "pumping"] => "[busybee] Failed to apply --worker-mode (ArgumentError: Invalid worker mode: :pumping. " \
                         "Valid: :polling, :streaming, :hybrid)"
  }.each do |flag, line|
    it "exits 1 on #{flag.join(' ')}, logging why on stdout and the backtrace on stderr" do
      result = run_busybee(*flag, "-a", gateway.address, "LoggingStreamWorker",
                           chdir: dir, env: BusybeeCommand::WITHOUT_RAILS)

      expect(result.status&.exitstatus).to eq(1), describe_exit(result)
      expect(messages(result.stdout)).to eq([line])
      expect(result.stderr).to include("(ArgumentError)")
    end
  end
end
