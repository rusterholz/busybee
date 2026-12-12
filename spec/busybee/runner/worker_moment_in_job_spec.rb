# frozen_string_literal: true

require "busybee/testing"

# A stop made from inside perform fires on_worker_stop_requested on the job's own
# thread, inside its correlation window. The moment's calls are the worker's, not
# that job's.
RSpec.describe "a worker moment fired from inside a job", :busybee do # rubocop:disable RSpec/DescribeClass
  let(:fired) { {} }
  let(:calls) { [] }
  let(:holder) { {} }
  let(:worker_class) do
    held = holder
    stub_const("StopsFromPerformWorker", Class.new(Busybee::Worker) do
      job_type "stops_from_perform"

      define_method(:perform) do
        held[:worker].stop!
        {}
      end
    end)
  end

  around { |example| isolate_busybee_hooks { example.run } }

  before do
    worker = holder[:worker] = start_test_worker(worker_class)
    Busybee.on_worker_stop_requested do |status|
      fired[:status] = status
      worker.client.publish_message("stop-requested", correlation_key: "worker")
    end
    Busybee.after_call { |call| calls << call }
    holder[:job] = build_test_job(type: "stops_from_perform", client: worker.client)
    worker.activate([holder[:job]])
  end

  it "attributes the moment's call to the status the moment fired with, and to no job" do
    expect(calls.select { |call| call.rpc == :publish_message }).to contain_exactly(
      an_object_having_attributes(job: nil, worker_status: equal(fired[:status]))
    )
  end

  it "leaves the job's own later calls attributed to the job" do
    expect(calls.find { |call| call.rpc == :complete_job }&.job).to equal(holder[:job])
  end
end
