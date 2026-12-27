# frozen_string_literal: true

require "concurrent"
require "monitor"

require "busybee/client/call"
require "busybee/durations"
require "busybee/error"
require "busybee/grpc/error"
require "busybee/logging"
require "busybee/runner"
require "busybee/worker/shutdown"

module Busybee
  class Runner
    # Streaming runner: receives jobs via client.open_job_stream.
    # The stream continuously pushes newly-activated jobs from the gateway.
    # Note: streams only receive jobs created after the stream opens;
    # pre-existing jobs require polling to retrieve.
    #
    # Two modes:
    # - buffer: true (default). A pump thread reads from the stream into a Queue;
    #   the main thread pops and processes sequentially. Better shutdown responsiveness
    #   and enables pump delay configuration.
    # - buffer: false. stream.each calls perform_job inline on the main thread.
    #   Simpler model for workers that don't need buffer features.
    class Streaming < Runner
      # @buffered_job_count tracks real jobs apart from Queue#size, so the depth
      # gauge ignores the :stop control sentinels the queue also carries.
      def initialize(worker_class, runtime_config: nil, client: nil)
        super
        @stop_lock = Monitor.new # the stop claim's slots, assigning @stream, and closing it
        return unless buffer?

        @job_buffer = Queue.new
        @streamed_job_count = Concurrent::AtomicFixnum.new(0) # every job the pump has read
        @buffered_job_count = Concurrent::AtomicFixnum.new(0)
        @peak_buffer_size = Concurrent::AtomicFixnum.new(0)
        @job_handoff_lock = Monitor.new # the pump's job in hand (@pump_job) and the one taken (@pump_job_taken)
      end

      def kill!(...)
        super
        @pump_thread&.kill
        return unless buffer?

        report_discarded_jobs
        @job_buffer.clear
        @buffered_job_count.value = 0 # cleared queue holds no real jobs
        @job_buffer.push(:stop)
      end

      private

      # A kill discards these jobs and runs no job hooks to say so. On the real
      # path on_worker_stop_requested has almost always fired already, and the later
      # worker hooks may be skipped or cut off. So this is the only sure record work
      # was dropped, and it must precede the clear that drops it.
      def report_discarded_jobs
        discarded = @buffered_job_count.value
        return unless discarded.positive?

        Logging.warn("Discarding #{discarded} buffered job(s) on kill! of #{logged_worker_name}", worker_status)
      end

      # Fills Runner#run!'s loop: open the job stream and process jobs (via the
      # pump + buffer, or inline). Raises a worker Shutdown to signal an error exit.
      # The worker snapshot attributing the stream-open fetch goes stale over the
      # stream's life; execute-time re-seeding keeps the per-job worker current.
      def run_loop
        stream = Client::Call.with_worker_status(worker_status) do
          @client.open_job_stream(job_type, job_timeout: @runtime_config.job_timeout)
        end
        @stop_lock.synchronize { @stream = stream }
        return cease_intake if intake_closed? # flagged before cease_intake locks: a close that missed the stream shows

        buffer? ? run_with_buffer : run_inline
      end

      # Stop new jobs arriving: close the stream (unblocking stream.each via
      # GRPC::Cancelled) and drop the :stop sentinel that unblocks a blocking pop.
      # The single intake-cessation point: announce_stop calls it before firing T1
      # (close-before-fire), and run!'s ensure again as the error-exit backstop.
      # Idempotent: a second close no-ops and extra sentinels are skipped on drain.
      def cease_intake
        @stop_lock.synchronize { @stream&.close }
        @job_buffer&.push(:stop) if buffer?
      end

      # Only our own close makes a stream refuse its first read, so that is a
      # clean end like any other.
      def each_streamed_job(&)
        @stream.each(&)
      rescue Busybee::StreamAlreadyClosed
        nil
      end

      # When buffered, join the pump and hand back its job and the buffered ones.
      # After a pump error like NoMemoryError each declines: activation timeouts return them.
      def drain_on_shutdown
        return unless buffer?

        @pump_thread&.join(teardown_seconds_left)
        hand_back_job_the_pump_holds
        handle_remaining_jobs_in_buffer
      end

      # Hands back the job a pump still in on_job_activated holds unbuffered, once the
      # drain's join gives up on it. The teardown closed the stream, so none follows.
      def hand_back_job_the_pump_holds
        held = @job_handoff_lock.synchronize { @pump_job if @pump_job && take_job(@pump_job) } # one hold: read and take
        handle_shutdown_job(held) if held
      end

      # The pump's job between its reading and its buffering goes to whichever
      # takes it first: the buffer, its activation's own handback, or a drain
      # done waiting for the pump. Every other job is the caller's.
      def take_job(job)
        return true unless buffer?

        @job_handoff_lock.synchronize do # re-entered from the pump and drain; activate_job's handback takes it fresh
          next true unless job.equal?(@pump_job)
          next false if job.equal?(@pump_job_taken)

          @pump_job_taken = job
        end
      end

      def current_buffer_size = @buffered_job_count&.value
      def peak_buffer_size = @peak_buffer_size&.value

      # Buffer a real job, keeping @buffered_job_count in step with @job_buffer's
      # real jobs. Increment before the push so the gauge never under-reports, and
      # roll back if the push raises, so a failed push can't leak phantom depth.
      # Increment and decrement, not AtomicFixnum#update, whose block re-runs in a
      # CAS loop under contention and would push twice.
      #
      # Take the high-water from increment's own return value, not a later read:
      # a consumer pop on another thread can decrement between the push and the
      # peak update, so re-reading would miss the depth this push actually hit.
      def buffer_job(job)
        depth = @buffered_job_count.increment
        pushed = false
        begin
          @job_buffer.push(job)
          pushed = true
        ensure
          @buffered_job_count.decrement unless pushed
        end
        @peak_buffer_size.update { |peak| [peak, depth].max }
      end

      def run_with_buffer
        @pump_thread = Thread.new { pump_stream_into_buffer }
        process_buffered_jobs
        raise_exit_error
      end

      def run_inline
        each_streamed_job do |job|
          activate_job(job, source: :stream)
          if intake_closed?
            handle_shutdown_job(job)
            break
          end

          execute_job(job)
        rescue Busybee::Worker::Shutdown => e
          declare_unhealthy(e)
          break
        end

        claim_clean_close
        raise_exit_error
      rescue Busybee::GRPC::Error => e
        raise if claim_stop(:gateway_error, e)
      end

      # The pump thread's body. The ensure is the backstop unblocking the main
      # thread's blocking pop: a no-op behind any earlier stop!, and reached live
      # only by the gateway closing the stream cleanly (:gateway_closed) or the
      # loop leaving on the fire alarm.
      def pump_stream_into_buffer
        ending_pump_on_error { pump_jobs }
      ensure
        ending_pump_on_error { claim_clean_close }
      end

      # The stream's clean end, for run_inline and the pump's backstop: claims the
      # stop as :gateway_closed, or the fire's reason. Nothing once a stop is
      # claimed, or a sibling closed the stream (its cascade gives the reason).
      def claim_clean_close
        stop!(reason: ending_reason(otherwise: :gateway_closed)) unless closed_by_sibling?
      end

      # Pump the stream into the buffer until it closes, a job read as a stop begins
      # included. An error ending it goes to end_pump; a clean close is absorbed.
      def pump_jobs
        delay = @runtime_config.buffer_throttle

        each_streamed_job do |job|
          @streamed_job_count.increment
          @job_handoff_lock.synchronize { @pump_job = job }
          activate_job(job, source: :stream, buffered: true)
          @job_handoff_lock.synchronize { buffer_job(job) if take_job(job) } # unless the drain took it, as one step
          sleep(Busybee::Durations.seconds_from(delay)) if delay
        end
      end

      # The pump's thread ends on nothing it raises: a stop announced here runs
      # on_worker_stop_requested on it, so even that hook's error comes to end_pump.
      def ending_pump_on_error
        yield
      rescue Exception => e # rubocop:disable Lint/RescueException
        end_pump(e, reason_for(e))
      end

      # Whatever ends the pump claims the stop like any other error (see
      # Stopping#claim_stop), raising the fire alarm for an unrecoverable one: the
      # main thread raises a winner as the run's exit error; a loser is a post-stop
      # error. A won claim announces the stop, and what that announcement raises
      # meets a stop already claimed: post-stop.
      def end_pump(error, reason)
        claim_stop(reason, error, exit_immediately: pulls_fire_alarm?(error))
      rescue Exception => e # rubocop:disable Lint/RescueException
        end_pump(e, reason_for(e))
      end

      # Reentrant, so a claim's own record may take it again.
      def synchronize_claim(&) = @stop_lock.synchronize(&)

      # The main thread's one place to work the buffer, until intake closes. With
      # a deadline (monotonic seconds) it also returns once that has passed with
      # the buffer empty; a deadline already past works what is buffered now.
      def process_buffered_jobs(wait_until: nil)
        loop do
          break if intake_closed?

          job = @job_buffer.pop(timeout: wait_until && [wait_until - monotonic_now, 0].max)
          break if job.nil? || job == :stop # nil: due, nothing buffered

          @buffered_job_count.decrement # a real job has left the buffer
          intake_closed? ? handle_shutdown_job(job) : execute_job(job)
        rescue Busybee::Worker::Shutdown => e
          declare_unhealthy(e)
        end
      end

      # Drain remaining buffer during shutdown, failing all jobs.
      def handle_remaining_jobs_in_buffer
        loop do
          job = @job_buffer.pop(true) # non-blocking
          next if job == :stop

          @buffered_job_count.decrement # a real job has left the buffer
          handle_shutdown_job(job)
        rescue ThreadError
          break # buffer empty
        end
      end

      def buffer? = @runtime_config.buffer
      def job_type = @worker_class.configuration.job_type
    end
  end
end

# Direct subclass loads after the class body; it requires this file back.
require "busybee/runner/hybrid"
