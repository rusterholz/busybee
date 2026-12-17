# frozen_string_literal: true

require "busybee/testing"

RSpec.describe Busybee::Testing::Helpers::HookFiring do
  let(:worker_class) do
    Class.new(Busybee::Worker) do
      job_type "fired"

      def perform = nil
    end
  end
  let(:seen) { [] }

  around do |example|
    isolate_busybee_hooks do
      example.run
    end
  end

  def failed_job(**) = build_test_job(type: "fired", status: :failed, **)

  describe "#fire_busybee_hooks" do
    it "runs each registered hook of the moment whose filters accept the carrier, against it" do
      Busybee.after_perform(status: :failed) { |job| seen << [:failed, job] }
      Busybee.after_perform(job_type: "fired") { |job| seen << [:typed, job] }
      job = failed_job

      fire_busybee_hooks(:after_perform, job)

      expect(seen).to eq([[:failed, job], [:typed, job]])
    end

    it "leaves a hook whose filters don't accept the carrier unrun, so wiring shows as effect" do
      Busybee.after_perform(job_type: "some_other_type") { |job| seen << job }

      fire_busybee_hooks(:after_perform, failed_job)

      expect(seen).to be_empty
    end

    it "fires only the named moment" do
      Busybee.on_job_executed { |job| seen << job }

      fire_busybee_hooks(:after_perform, failed_job)

      expect(seen).to be_empty
    end

    it "skips the before_perform hooks after one that resolves the job, as a worker does" do
      Busybee.before_perform do |job|
        seen << :gate
        job.fail!("declined")
      end
      Busybee.before_perform { seen << :later }

      fire_busybee_hooks(:before_perform, build_test_job(type: "fired"))

      expect(seen).to eq([:gate])
    end

    it "fires every before_perform hook at a job built already resolved" do
      Busybee.before_perform { seen << :first }
      Busybee.before_perform { seen << :second }

      fire_busybee_hooks(:before_perform, failed_job)

      expect(seen).to eq(%i[first second])
    end

    it "returns the carrier it was given" do
      job = failed_job

      expect(fire_busybee_hooks(:after_perform, job)).to be(job)
    end

    it "raises what a hook body raises, rather than logging it" do
      Busybee.on_job_executed { |_job| raise ArgumentError, "hook bug" }

      expect { fire_busybee_hooks(:on_job_executed, failed_job) }.to raise_error(ArgumentError, "hook bug")
    end

    describe "an observing chain, built as a worker builds it" do
      it "logs an error an around_job_execution hook raises, rather than raising it" do
        Busybee.around_job_execution do |_job, perform|
          perform.call
          raise ArgumentError, "hook bug"
        end
        lines = capture_busybee_log { fire_busybee_hooks(:around_job_execution, build_test_job(type: "fired")) }

        expect(lines.grep(/Ignoring error raised by a hook/)).to contain_exactly(/\(ArgumentError: hook bug\)\z/)
      end

      it "logs an error an around_call hook raises, and still continues" do
        call = build_test_call(:complete_job, attempted: false)
        Busybee.around_call { |_call, _continue| raise ArgumentError, "hook bug" }
        continued = false
        lines = capture_busybee_log { fire_busybee_hooks(:around_call, call) { continued = true } }

        expect(continued).to be(true)
        expect(lines.grep(/Ignoring error raised by a hook/)).to contain_exactly(/\(ArgumentError: hook bug\)\z/)
      end

      it "raises a Shutdown from the block past an around_job_execution that rescues it" do
        Busybee.around_job_execution do |_job, perform|
          perform.call
        rescue Exception # rubocop:disable Lint/RescueException
          nil
        end

        expect do
          fire_busybee_hooks(:around_job_execution, build_test_job(type: "fired")) do
            raise Busybee::Worker::Shutdown, "replica lag"
          end
        end.to raise_error(Busybee::Worker::Shutdown, /replica lag/)
      end

      it "raises a fire alarm from the block past an around_job_execution that rescues it" do
        Busybee.around_job_execution do |_job, perform|
          perform.call
        rescue Exception # rubocop:disable Lint/RescueException
          nil
        end

        expect do
          fire_busybee_hooks(:around_job_execution, build_test_job(type: "fired")) do
            raise NotImplementedError, "out of luck"
          end
        end.to raise_error(NotImplementedError, "out of luck")
      end
    end

    describe "around a continuation" do
      before do
        Busybee.around_perform do |_job, perform|
          seen << :enter
          perform.call
          seen << :exit
        end
      end

      it "runs the block as the continuation, inside every matching hook" do
        fire_busybee_hooks(:around_perform, build_test_job(type: "fired")) { seen << :inner }

        expect(seen).to eq(%i[enter inner exit])
      end

      it "still descends with no block" do
        fire_busybee_hooks(:around_perform, build_test_job(type: "fired"))

        expect(seen).to eq(%i[enter exit])
      end

      it "raises the block's error past an around_perform that rescues it, as production does" do
        Busybee.around_perform do |_job, perform|
          perform.call
        rescue ArgumentError
          seen << :rescued
        end

        expect { fire_busybee_hooks(:around_perform, build_test_job(type: "fired")) { raise ArgumentError, "boom" } }.
          to raise_error(ArgumentError, "boom")
        expect(seen).to eq(%i[enter rescued])
      end
    end

    %i[around_perform around_job_execution].each do |type|
      it "records a Hash the block returns as the job's result for #{type}, before the hooks unwind" do
        observed = []
        Busybee.public_send(type) do |job, continue|
          continue.call
          observed << job.result
        end

        fire_busybee_hooks(type, build_test_job(type: "fired")) { { total: 5 } }

        expect(observed.first).to be_a(ActiveSupport::HashWithIndifferentAccess).and(be_frozen)
        expect(observed.first[:total]).to eq(5)
      end

      it "returns the job's result from perform.call for #{type}, as production does" do
        returned = nil
        Busybee.public_send(type) { |_job, continue| returned = continue.call }

        fire_busybee_hooks(type, build_test_job(type: "fired")) { { total: 5 } }

        expect(returned).to be_a(ActiveSupport::HashWithIndifferentAccess).and(be_frozen)
        expect(returned[:total]).to eq(5)
      end

      context "with a job of a worker that completes its own jobs, for #{type}" do
        let(:self_completing) do
          Class.new(Busybee::Worker) do
            job_type "fired"
            complete_job_on_success false
          end
        end
        let(:returned) { {} }

        before do
          Busybee.public_send(type) do |job, perform|
            returned[:value] = perform.call
            returned[:result] = job.result
          end
        end

        it "returns the block's own value from perform.call, recording no result" do
          total = { total: 5 }

          fire_busybee_hooks(type, build_test_job(worker_class: self_completing)) { total }

          expect(returned[:value]).to equal(total)
          expect(returned[:result]).to be_nil
        end

        it "returns a value other than a Hash too" do
          fire_busybee_hooks(type, build_test_job(worker_class: self_completing)) { :handed_off }

          expect(returned[:value]).to eq(:handed_off)
        end

        it "reads the worker from the job's attached instance as well" do
          job = build_test_job(type: "fired")
          job.set_context(worker: self_completing.new(job))

          fire_busybee_hooks(type, job) { :handed_off }

          expect(returned[:value]).to eq(:handed_off)
        end

        it "returns the job's result when a hook resolved the job before the block's turn" do
          Busybee.public_send(type) do |job, perform|
            job.complete!(done: "early")
            perform.call
          end

          fire_busybee_hooks(type, build_test_job(worker_class: self_completing)) { :block_value }

          expect(returned[:value]).to eq("done" => "early")
        end
      end
    end

    describe "worker moments" do
      before { Busybee.on_worker_shutdown { |status| seen << status } }

      it "takes a built Worker::Status" do
        status = build_test_worker_status(worker_class: worker_class)

        fire_busybee_hooks(:on_worker_shutdown, status)

        expect(seen).to eq([status])
      end

      it "takes a test worker, firing with a real snapshot of it" do
        worker = start_test_worker(worker_class)

        expect(fire_busybee_hooks(:on_worker_shutdown, worker)).to be(worker)
        expect(seen).to contain_exactly(an_instance_of(Busybee::Worker::Status).
                                          and(have_attributes(worker_class: worker_class)))
      end
    end

    it "takes a Call for a call moment" do
      Busybee.after_call { |call| seen << call }
      call = build_test_call(:complete_job)

      fire_busybee_hooks(:after_call, call)

      expect(seen).to eq([call])
    end

    it "refuses a carrier of the wrong kind for the moment, naming the right one" do
      expect { fire_busybee_hooks(:after_call, failed_job) }.to raise_error(ArgumentError, /after_call.*Busybee::Client::Call/)
      expect { fire_busybee_hooks(:on_worker_started, failed_job) }.to raise_error(ArgumentError, /Worker::Status/)
    end

    it "refuses an unknown moment" do
      expect { fire_busybee_hooks(:after_everything, failed_job) }.to raise_error(ArgumentError, /after_everything/)
    end

    describe "under without_busybee_hooks" do
      before { Busybee.after_call { |call| seen << call } }

      it "raises rather than firing nothing, naming the suppression" do
        without_busybee_hooks(:call) do
          expect { fire_busybee_hooks(:after_call, build_test_call(:complete_job)) }.
            to raise_error(ArgumentError, /after_call.*without_busybee_hooks/m)
        end
      end

      it "runs the hooks registered inside the suppression" do
        without_busybee_hooks(:call) do
          Busybee.after_call { |call| seen << [:inside, call] }
          fire_busybee_hooks(:after_call, build_test_call(:complete_job))
        end

        expect(seen.map(&:first)).to eq([:inside])
      end
    end

    describe "correlation" do
      let(:client) { build_test_client }
      let(:status) { build_test_worker_status(worker_class: worker_class) }
      let(:job) { build_test_job(type: "fired", client: client, worker_status: status) }
      let(:calls) { [] }

      before do
        Busybee.after_call { |call| calls << call }
        publish = ->(carrier) { carrier.client.publish_message("probe", correlation_key: "k") }
        Busybee.before_perform(&publish)
        Busybee.on_job_activated(&publish)
      end

      it "attributes a call made from a perform hook to the job, as perform does" do
        fire_busybee_hooks(:before_perform, job)

        expect(calls).to contain_exactly(have_attributes(rpc: :publish_message, job: job, worker_status: status))
      end

      it "attributes a call made from a job-lifecycle hook to the job's worker status" do
        fire_busybee_hooks(:on_job_activated, job)

        expect(calls).to contain_exactly(have_attributes(job: nil, worker_status: status))
      end

      it "attributes a call made from a worker hook to the status it fires with, as a running worker does" do
        wire = client
        Busybee.on_worker_shutdown { wire.publish_message("probe", correlation_key: "k") }

        fire_busybee_hooks(:on_worker_shutdown, status)

        expect(calls).to contain_exactly(have_attributes(job: nil, worker_status: status))
      end
    end

    describe "the host app's boundary" do
      around do |example|
        original = Busybee::Runner::AppBoundary.wrapper
        Busybee::Runner::AppBoundary.wrapper = lambda do |source, &block|
          (Thread.current[:spec_app_boundary] ||= []).push(source)
          block.call
        ensure
          Thread.current[:spec_app_boundary].pop
        end
        example.run
      ensure
        Busybee::Runner::AppBoundary.wrapper = original
      end

      it "fires job and worker moments inside it, as production does, and call moments in none of their own" do
        carriers = {
          job: build_test_job(type: "fired"),
          worker: build_test_worker_status(worker_class: worker_class),
          call: build_test_call(:complete_job)
        }
        Busybee::Hooks::HOOK_TYPES.each do |type|
          Busybee::Hooks.register(type, ->(*) { seen << [type, (Thread.current[:spec_app_boundary] || []).dup] })
        end

        Busybee::Hooks::HOOK_NOUN.each { |type, noun| fire_busybee_hooks(type, carriers.fetch(noun)) }

        expected = { job: ["job.busybee"], worker: ["worker.busybee"], call: [] }
        expect(seen).to eq(Busybee::Hooks::HOOK_NOUN.map { |type, noun| [type, expected.fetch(noun)] })
      end
    end

    it "can fire every one of the 14 moments with a buildable carrier" do
      carriers = {
        job: build_test_job(type: "fired"),
        worker: build_test_worker_status(worker_class: worker_class),
        call: build_test_call(:complete_job)
      }
      Busybee::Hooks::HOOK_TYPES.each do |type|
        Busybee::Hooks.register(type, ->(*) { seen << type })
      end

      Busybee::Hooks::HOOK_NOUN.each { |type, noun| fire_busybee_hooks(type, carriers.fetch(noun)) }

      expect(seen).to eq(Busybee::Hooks::HOOK_TYPES)
    end
  end
end
