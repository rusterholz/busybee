# frozen_string_literal: true

require "active_support/core_ext/numeric/time"
require "tempfile"

require "busybee/hooks/filters"
require "busybee/testing"

RSpec.describe Busybee::Testing::Helpers::Builders do
  let(:worker_class) do
    Class.new(Busybee::Worker) do
      job_type "test-worker"
      strict_outputs false

      def perform = { status: "done" }
    end
  end

  describe "#build_test_worker_status" do
    it "returns a real Worker::Status" do
      expect(build_test_worker_status(worker_class: worker_class)).to be_a(Busybee::Worker::Status)
    end

    it "derives job_type from the worker class rather than taking it beside it" do
      status = build_test_worker_status(worker_class: worker_class)

      expect(status.job_type).to eq("test-worker")
    end

    it "carries counters and gauges" do
      status = build_test_worker_status(worker_class: worker_class, total_job_count: 7,
                                        failed_job_count: 2, current_buffer_size: 3)

      expect(status).to have_attributes(total_job_count: 7, failed_job_count: 2, current_buffer_size: 3)
    end

    it "stamps the lifecycle moments it is asked for, and no others" do
      status = build_test_worker_status(worker_class: worker_class,
                                        moments: %i[started_at stop_requested_at])

      expect(status).to have_attributes(started_at: be_a(Time), stop_requested_at: be_a(Time),
                                        stopping_at: nil, shutdown_at: nil)
    end

    it "projects a real exception onto the error axis" do
      status = build_test_worker_status(worker_class: worker_class, error: ArgumentError.new("bad input"))

      expect(status).to have_attributes(error_class: ArgumentError, error_message: "bad input")
    end

    it "reads worker_name live from the gem config, since a Status has no such field" do
      status = build_test_worker_status(worker_class: worker_class)

      expect(status.worker_name).to eq(Busybee.worker_name)
    end
  end

  describe "#build_test_client" do
    around { |example| isolate_busybee_hooks { example.run } }

    it "is a real Busybee::Client" do
      expect(build_test_client).to be_a(Busybee::Client)
    end

    it "answers the common operations without any programming" do
      expect { build_test_client.complete_job(42, vars: { ok: true }) }.not_to raise_error
    end

    it "answers assign_business_id without any programming" do
      expect(build_test_client.assign_business_id(42, "ORD-1")).to be_truthy
    end

    it "answers starting and canceling an instance without any programming" do
      client = build_test_client

      expect(client.start_instance("order-fulfillment")).to be_an(Integer)
      expect(client.cancel_instance(42)).to be(true)
    end

    it "answers deploying and resolving an incident without any programming" do
      client = build_test_client

      Tempfile.create(["order", ".bpmn"]) do |file|
        expect(client.deploy_process(file.path)).to eq({})
      end
      expect(client.resolve_incident(42)).to be(true)
    end

    it "has a default for every message RPC busybee issues; the job stream needs an operation" do
      expected = Busybee::Hooks::Filters::RPCS - %i[stream_activated_jobs]

      expect(Busybee::Testing::Client::DEFAULT_RESPONSES.keys).to match_array(expected)
    end

    it "takes a programmed response, the block being the handler" do
      client = build_test_client
      client.on(:publish_message) { Busybee::GRPC::PublishMessageResponse.new(key: 99) }

      expect(client.publish_message("order-ready", correlation_key: "order-1")).to eq(99)
    end

    it "turns a raised GRPC::BadStatus into the gem's own error, as the wire would" do
      client = build_test_client
      client.on(:complete_job) { raise GRPC::Internal, "storage unavailable" }

      expect { client.complete_job(42) }.to raise_error(Busybee::GRPC::Error) { |error|
        expect(error.grpc_status).to eq(:internal)
      }
    end

    it "records every request that reached it, programmed or not" do
      client = build_test_client
      client.complete_job(7, vars: { a: 1 })

      expect(client.received(:complete_job).map(&:jobKey)).to eq([7])
    end

    it "records nothing for an rpc that was never called" do
      expect(build_test_client.received(:fail_job)).to be_empty
    end

    # The reason this builder exists. A doubled client sits *above* run_hooked,
    # which is the seam the call hooks hang off, so with one in place no call hook
    # can fire at all: the gap this whole surface was built to close.
    it "fires the call hooks, because everything above the wire is real" do
      observed = []
      Busybee.before_call { |call| observed << [:before_call, call.rpc] }
      Busybee.after_call { |call| observed << [:after_call, call.rpc, call.status] }

      build_test_client.complete_job(42)

      expect(observed).to eq([%i[before_call complete_job], %i[after_call complete_job succeeded]])
    end

    it "shows a failed call to after_call as errored" do
      statuses = []
      Busybee.after_call { |call| statuses << call.status }
      client = build_test_client
      client.on(:complete_job) { raise GRPC::Internal, "nope" }

      expect { client.complete_job(42) }.to raise_error(Busybee::GRPC::Error)
      expect(statuses).to eq([:errored])
    end
  end

  describe "#build_test_job" do
    around { |example| isolate_busybee_hooks { example.run } }

    it "returns a Busybee::Job" do
      job = build_test_job
      expect(job).to be_a(Busybee::Job)
    end

    it "starts with :ready status" do
      job = build_test_job
      expect(job).to be_ready
    end

    it "parses variables into the job" do
      job = build_test_job(variables: { order_id: 42, name: "test" })
      expect(job.variables[:order_id]).to eq(42)
      expect(job.variables[:name]).to eq("test")
    end

    it "parses headers into the job" do
      job = build_test_job(headers: { algorithm: "haversine" })
      expect(job.headers[:algorithm]).to eq("haversine")
    end

    it "defaults to empty variables and headers" do
      job = build_test_job
      expect(job.variables).to be_empty
      expect(job.headers).to be_empty
    end

    it "uses the provided bpmn_process_id" do
      job = build_test_job(bpmn_process_id: "my-process")
      expect(job.bpmn_process_id).to eq("my-process")
    end

    it "uses the provided retries count" do
      job = build_test_job(retries: 5)
      expect(job.retries).to eq(5)
    end

    it "uses the provided key" do
      job = build_test_job(key: 9876)
      expect(job.key).to eq(9876)
    end

    it "uses the provided priority" do
      job = build_test_job(priority: 75)
      expect(job.priority).to eq(75)
    end

    it "defaults priority to zero, Zeebe's own default" do
      expect(build_test_job.priority).to eq(0)
    end

    it "uses the provided process instance business ID, as if the job arrived with it" do
      job = build_test_job(process_instance_business_id: "ORD-1")

      expect(job.process_instance_business_id).to eq("ORD-1")
      expect { job.process_instance_business_id = "ORD-2" }.to raise_error(Busybee::BusinessIdAlreadyAssigned)
    end

    it "defaults to no process instance business ID" do
      expect(build_test_job.process_instance_business_id).to be_nil
    end

    it "defaults to a random key when none is given" do
      keys = Array.new(5) { build_test_job.key }
      expect(keys.uniq.size).to be > 1
    end

    describe "the client it resolves through" do
      it "accepts complete!" do
        job = build_test_job
        expect { job.complete!(result: "ok") }.not_to raise_error
        expect(job).to be_complete
      end

      it "accepts fail!" do
        job = build_test_job
        expect { job.fail!("something went wrong") }.not_to raise_error
        expect(job).to be_failed
      end

      it "accepts throw_bpmn_error!" do
        job = build_test_job
        expect { job.throw_bpmn_error!(:not_found, "gone") }.not_to raise_error
        expect(job).to be_error
      end

      it "accepts update_retries" do
        job = build_test_job
        expect { job.update_retries(5) }.not_to raise_error
      end

      it "accepts update_timeout" do
        job = build_test_job
        expect { job.update_timeout(30_000) }.not_to raise_error
      end

      it "accepts update_priority" do
        job = build_test_job
        expect { job.update_priority(90) }.to change(job, :priority).from(0).to(90)
      end

      it "accepts complete! carrying a staged business ID" do
        job = build_test_job
        job.process_instance_business_id = "ORD-2"

        expect { job.complete! }.not_to raise_error
        expect(job.process_instance_business_id).to eq("ORD-2")
      end
    end

    # The job is a real ActivatedJob proto, so it validates its own field types.
    # A double accepted anything, which meant a spec could hold a job production
    # could never produce.
    it "refuses a key the wire could not carry" do
      expect { build_test_job(key: "abc") }.to raise_error(Google::Protobuf::TypeError)
    end

    it "exposes the activation facts a hook filters on" do
      status = build_test_worker_status(worker_class: worker_class)
      job = build_test_job(type: "test-worker", worker_class: worker_class,
                           worker_status: status, source: :stream, buffered: true)

      expect(job).to have_attributes(job_type: "test-worker", worker_class: worker_class,
                                     worker_status: status, source: :stream, buffered?: true)
    end

    describe "the job type" do
      it "is its worker_class's, so a job_type: hook fires for it" do
        fired = []
        Busybee.on_job_executed(job_type: "test-worker") { |job| fired << job.job_type }

        fire_busybee_hooks(:on_job_executed, build_test_job(worker_class: worker_class, status: :complete))

        expect(fired).to eq(["test-worker"])
      end

      it "is the one given, when given beside a worker_class" do
        expect(build_test_job(type: "other", worker_class: worker_class).job_type).to eq("other")
      end

      it "is \"test\" with neither" do
        expect(build_test_job.job_type).to eq("test")
      end
    end

    context "when failed with no backoff named" do
      let(:client) { build_test_client }
      let(:backoff_worker) { Class.new(worker_class) { fail_job_backoff 30_000 } }

      def backoff_sent = client.received(:fail_job).map(&:retryBackOff)

      it "sends its worker_class's fail_job_backoff, as the worker would" do
        build_test_job(worker_class: backoff_worker, client: client).fail!("refused")

        expect(backoff_sent).to eq([30_000])
      end

      it "sends the gem default without a worker_class" do
        build_test_job(client: client).fail!("refused")

        expect(backoff_sent).to eq([Busybee.default_fail_job_backoff])
      end

      it "sends one set through set_context, which labels nothing" do
        job = build_test_job(client: client).set_context(fail_job_backoff: 1_234)
        job.fail!("refused")

        expect(backoff_sent).to eq([1_234])
        expect(job.context_tags.merge(job.logging_context)).not_to include(:fail_job_backoff)
      end
    end

    it "has no source unless given one, as no transport delivered it" do
      expect(build_test_job.source).to be_nil
    end

    it "stamps activation, so a job handed to a hook looks activated" do
      expect(build_test_job.activated_at).to be_a(Time)
    end

    it "can be left unactivated for a spec that stamps the lifecycle itself" do
      expect(build_test_job(activated: false).activated_at).to be_nil
    end

    it "carries the element it was given into the job and its logging context" do
      job = build_test_job(element_id: "review-task", tenant_id: "acme")

      expect(job.element_id).to eq("review-task")
      expect(job.logging_context[:element_id]).to eq("review-task")
    end

    it "resolves through a real client when given one, so call hooks fire" do
      observed = []
      Busybee.after_call { |call| observed << [call.rpc, call.job&.key] }
      client = build_test_client
      job = build_test_job(key: 4242, client: client)

      job.complete!(ok: true)

      expect(observed).to eq([[:complete_job, 4242]])
      expect(client.received(:complete_job).map(&:jobKey)).to eq([4242])
    end

    it "hands back a job already in a terminal state when asked" do
      expect(build_test_job(status: :complete)).to be_complete
      expect(build_test_job(status: :failed)).to be_failed
      expect(build_test_job(status: :error)).to be_error
    end

    describe "the error a resolved job carries" do
      it "is a raised RuntimeError when failed with none given, as a perform that raises leaves it" do
        job = build_test_job(status: :failed)

        expect(job.error).to be_a(RuntimeError).and have_attributes(message: "test failure")
        expect(job.error.backtrace).not_to be_empty
        expect(job.error_message).to eq("test failure")
      end

      it "is the one given, so an error: hook fires for a failed job" do
        fired = []
        Busybee.on_job_executed(error: IOError) { |job| fired << job.error_message }
        error = IOError.new("carrier down")

        fire_busybee_hooks(:on_job_executed, build_test_job(status: :failed, error: error))

        expect(fired).to eq(["carrier down"])
      end

      it "is the one given to a job that threw a BPMN error, whose code it names" do
        error = ArgumentError.new("no such order")
        job = build_test_job(status: :error, error: error)

        expect(job).to have_attributes(error: error, error_code: "ARGUMENT_ERROR", error_message: "no such order")
      end

      it "is refused without a failed or error status" do
        expect { build_test_job(error: RuntimeError.new) }.to raise_error(ArgumentError, /error:/)
        expect { build_test_job(status: :complete, error: RuntimeError.new) }.to raise_error(ArgumentError, /error:/)
      end

      it "is refused unless it is an exception, naming what was given" do
        expect { build_test_job(status: :error, error: "ORDER_NOT_FOUND") }.
          to raise_error(ArgumentError, /error: .*"ORDER_NOT_FOUND"/)
      end
    end

    it "reaches that state through the real resolution, not by assignment" do
      client = build_test_client
      job = build_test_job(key: 77, status: :complete, client: client)

      expect(client.received(:complete_job).map(&:jobKey)).to eq([77])
      expect(job.resolved_at).to be_a(Time)
    end

    # Fixture construction must not fire the hooks the spec is about to observe.
    # Resolving a job runs a real client call, so without suppression a spec's own
    # after_call would record its setup as though it were the run under test.
    it "builds its fixture without firing the hooks under test" do
      fired = []
      Busybee.on_job_activated { fired << :activated }
      Busybee.after_call { fired << :call }

      build_test_job(status: :complete)

      expect(fired).to be_empty
    end

    it "leaves the registry as it found it" do
      Busybee.after_call { nil }

      build_test_job(status: :complete)

      expect(Busybee::Hooks.hooks_for(:after_call).size).to eq(1)
    end
  end

  describe "#build_test_call" do
    it "returns a real Call driven through its own state machine" do
      call = build_test_call(:complete_job)

      expect(call).to be_a(Busybee::Client::Call)
      expect(call).to have_attributes(rpc: :complete_job, attempts: 1, status: :succeeded, grpc_status: :ok)
    end

    it "observes a real network span rather than being told one" do
      call = build_test_call(:complete_job)

      expect(call.network_ms).to be > 0
    end

    it "reads network: as a duration, a bare number meaning milliseconds" do
      expect(build_test_call(:complete_job, network: 5).network_ms).to be_between(5, 1000)
      expect(build_test_call(:complete_job, network: 0.03.seconds).network_ms).to be_between(30, 1000)
    end

    it "leaves an unattempted call with nothing observed" do
      call = build_test_call(:complete_job, attempted: false)

      expect(call).to have_attributes(attempts: 0, network_ms: nil)
      expect(call).to be_pending
    end

    it "carries the result the wire handed back" do
      response = Busybee::GRPC::CompleteJobResponse.new

      expect(build_test_call(:complete_job, result: response).result).to eq(response)
    end

    it "records a failure the way the seam records one" do
      call = build_test_call(:complete_job, status: :errored, error: GRPC::Internal.new("storage gone"))

      expect(call).to be_errored
      expect(call.error).to be_a(Busybee::GRPC::Error)
      expect(call.grpc_status).to eq(:internal)
    end

    it "computes its projections from correlation instead of having them authored" do
      status = build_test_worker_status(worker_class: worker_class)
      job = build_test_job(key: 515, bpmn_process_id: "ship-order", worker_status: status)

      call = build_test_call(:complete_job, job: job)

      expect(call.logging_context).to include(job_key: 515, bpmn_process_id: "ship-order",
                                              job_type: "test-worker", rpc: :complete_job)
    end

    it "correlates a fetch call to the worker with no job in scope" do
      status = build_test_worker_status(worker_class: worker_class)

      call = build_test_call(:activate_jobs, worker_status: status)

      expect(call.worker_status).to eq(status)
      expect(call.job).to be_nil
      expect(call.context_tags).not_to include(:job_key)
    end
  end
end
