# frozen_string_literal: true

require "busybee/backoff"
require "busybee/client/call"
require "busybee/durations"
require "busybee/grpc/error"
require "busybee/runner/polled_batches"
require "busybee/runner/streaming"
require "busybee/worker/shutdown"

module Busybee
  class Runner
    # Hybrid runner: a stream for new jobs, and polls for every job the stream
    # won't bring, for the whole run: the backlog at start, then jobs that time
    # out or are yielded, which the engine hands only to pollers. The pump thread
    # reads the stream into the buffer; the main thread does every perform_job
    # (sequential guarantee) and every poll, between buffered jobs.
    class Hybrid < Streaming
      include PolledBatches

      private

      # Always uses pump thread + buffer: polling between buffered jobs requires it.
      def buffer?
        true
      end

      def run_with_buffer
        @pump_thread = Thread.new { pump_stream_into_buffer }
        poll_while_working_the_buffer
        raise_exit_error
      end

      # The main thread's loop. A poll goes out only when one is due and the
      # buffer is empty: at once after an answer with jobs (the start-up drain is
      # just such a run of answers), after a backed-off pause after an empty one.
      def poll_while_working_the_buffer
        backoff = Backoff.new(cap: Durations.seconds_from(@runtime_config.max_poll_backoff))
        poll_due_at = monotonic_now
        loop do
          process_buffered_jobs(wait_until: poll_due_at)
          break if intake_closed?

          poll_due_at = monotonic_now + pause_after(poll_for_jobs, backoff)
        end
      end

      # Only a poll's answer moves the backoff; a refused poll has waited already.
      def pause_after(found, backoff)
        return 0 if found.nil?
        return backoff.next_delay if found.zero?

        backoff.reset
        0
      end

      # One immediate-answer poll, its jobs worked as they arrive: the count, or
      # nil when the gateway refused it.
      def poll_for_jobs
        refusal = nil
        found = Client::Call.with_worker_status(worker_status) do # attributed to the worker, as Polling's are
          each_polled_job(**poll_options) { |job| take_polled_job(job) }
        rescue Busybee::GRPC::Error => e
          refusal = e
        end
        handle_grpc_error(refusal) if refusal # outside the rescue: a backpressure wait works jobs
        found unless refusal
      end

      # handle_grpc_error's wait out backpressure, here working stream jobs as
      # they arrive; the engine still takes their completions.
      def back_off(seconds) = process_buffered_jobs(wait_until: monotonic_now + seconds)

      def poll_options
        @poll_options ||= @runtime_config.polling_options.merge(request_timeout: -1)
      end

      # Stream jobs buffered meanwhile come next: keeping up with the stream
      # comes before the rest of a batch.
      def take_polled_job(job)
        activate_job(job, source: :poll)
        if intake_closed?
          handle_shutdown_job(job)
        else
          execute_job(job)
          process_buffered_jobs(wait_until: monotonic_now)
        end
      rescue Busybee::Worker::Shutdown => e
        declare_unhealthy(e)
      end
    end
  end
end
