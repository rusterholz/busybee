# frozen_string_literal: true

require "busybee/testing"

# hooks.md's table of each carrier's context_tags keys, read back against carriers
# built with every key populated, so the published label set and the code agree.
RSpec.describe "the published context_tags table" do # rubocop:disable RSpec/DescribeClass
  let(:worker_class) { stub_const("LabelTableWorker", Class.new(Busybee::Worker) { job_type "label_table" }) }
  let(:status) { build_test_worker_status(worker_class: worker_class, reason: :sigterm, error: IOError.new("gone")) }
  let(:job) { build_test_job(type: "label_table", worker_class: worker_class, source: :poll) }

  def errored_call(**correlation)
    build_test_call(:complete_job, status: :errored, error: GRPC::Internal.new("storage gone"), **correlation)
  end

  it "lists a job's keys" do
    job._record_error(IOError.new("closed stream"))

    expect_table_row("`Job`", job)
  end

  it "lists a worker status's keys" do
    expect_table_row("`Worker::Status`", status)
  end

  it "lists a call's own keys" do
    expect_table_row("`Client::Call`", errored_call)
  end

  it "adds the worker's keys to a call inside a running worker" do
    expect_table_row("`Client::Call` inside a running worker", errored_call(worker_status: status), base: "`Client::Call`")
  end

  it "adds the job's keys to a call made with a job" do
    expect_table_row("`Client::Call` made with a job", errored_call(job: job), base: "`Client::Call`")
  end

  def expect_table_row(carrier, projectable, base: nil)
    documented = table_keys(carrier)
    documented |= table_keys(base) if base

    expect(projectable.context_tags.keys).to match_array(documented),
                                             "hooks.md's context_tags table row for #{carrier} " \
                                             "lists #{documented.sort.inspect}, but the carrier has " \
                                             "#{projectable.context_tags.keys.sort.inspect}"
  end

  def table_keys(carrier)
    row = table.find { |line| line.split("|")[1].strip == carrier }
    raise "hooks.md's context_tags table has no row for #{carrier}" unless row

    row.split("|")[2].scan(/`(\w+)`/).flatten.map(&:to_sym)
  end

  def table
    section = hooks_doc[/^\| Carrier \| `context_tags` keys \|$(.*?)^$/m, 1]
    raise "hooks.md has no context_tags table" unless section

    section.lines.select { |line| line.start_with?("| `") }
  end

  def hooks_doc
    @hooks_doc ||= File.read(File.expand_path("../../../docs/hooks.md", __dir__), encoding: "UTF-8")
  end
end
