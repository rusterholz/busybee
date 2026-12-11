# frozen_string_literal: true

# A worker listing a gRPC status class in shutdown_on, whose perform makes a
# client call the gateway refuses: busybee's own gateway error fails the job
# like any other error, and the worker carries on.
RSpec.describe "shutdown_on a gRPC status, against busybee's own call", :gateway do # rubocop:disable RSpec/DescribeClass
  around { |example| isolate_busybee_hooks { example.run } }

  before do
    gateway.on(:publish_message) { raise GRPC::Unavailable, "gateway gone" }
    gateway.on(:fail_job) { Busybee::GRPC::FailJobResponse.new }
  end

  let(:worker_class) do
    Class.new(Busybee::Worker) do
      job_type "gateway_error_shutdown_on"
      shutdown_on GRPC::Unavailable

      def perform
        client.publish_message("charged", correlation_key: "order-1")
        {}
      end
    end
  end

  it "fails each job and keeps the worker running" do
    jobs = (1..3).map { |key| build_test_job(type: "gateway_error_shutdown_on", key: key, client: gateway.client) }
    worker = start_test_worker(worker_class, client: gateway.client)
    begin
      worker.activate(jobs)
      running = !worker.stopping?
    ensure
      worker.stop!
    end

    aggregate_failures do
      expect(running).to be true
      expect(jobs.map(&:status)).to eq(%i[failed failed failed])
      expect(jobs.first.error).to be_a(Busybee::GRPC::Error)
      expect(gateway.received(:fail_job).map(&:jobKey)).to eq([1, 2, 3])
    end
  end
end
