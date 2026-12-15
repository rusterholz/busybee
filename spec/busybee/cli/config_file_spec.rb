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
    ]
  }.each do |what, (yaml, error)|
    it "exits 1 on #{what}, logging why on stdout and the backtrace on stderr" do
      result = run_with_config(yaml)

      expect(result.status&.exitstatus).to eq(1), describe_exit(result)
      expect(messages(result.stdout)).to eq([failure_line(error)])
      expect(result.stderr).to include("(ArgumentError)")
    end
  end

  it "exits 1 on YAML that doesn't parse, logging why" do
    result = run_with_config("workers: [LoggingStreamWorker\n")

    expect(result.status&.exitstatus).to eq(1), describe_exit(result)
    expect(messages(result.stdout)).to contain_exactly(start_with(failure_line("Psych::SyntaxError: ")[0..-2]))
    expect(result.stderr).to include("(Psych::SyntaxError)")
  end
end
