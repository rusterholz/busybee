# frozen_string_literal: true

module Busybee
  class Workflow
    # Layer 2: conveniences that expand into several BPMN elements. Each one is
    # an ordinary method written in terms of Layer 1, which is the point: there
    # is no macro system to learn, and an application adds its own the same way,
    # as methods on its workflow classes or in a module they include.
    module Sugar
      # A guard clause. Carry on if the condition holds; otherwise do the block
      # and stop.
      #
      #   guard :in_stock?, "in_stock = true", otherwise: :order_rejected do
      #     task :notify_out_of_stock
      #   end
      #
      # Expands to: an exclusive gateway, and a default branch that ends.
      def guard(id, condition, otherwise:, &block)
        exit_id = otherwise
        decide id do
          branch "Yes", if: condition
          otherwise "No" do
            instance_exec(&block) if block
            finish exit_id
          end
        end
      end

      # Business-level retry with a pause between attempts, for failures that a
      # worker reports as a BPMN error rather than by failing the job.
      #
      #   retrying :reserve_stock, on: error("STOCK_LOCKED"), attempts: 5, wait: "PT30S",
      #            give_up: -> { finish :stock_unavailable } do
      #     task :reserve_items
      #   end
      #
      # Expands to: a subprocess, an error boundary event, a script task that
      # counts, a gateway, a timer, and a flow back to the start.
      def retrying(id, on:, attempts:, wait:, give_up:, &block)
        caught = on
        count = "#{id}_attempts"
        scope id do
          instance_exec(&block)
          on caught do
            script :"#{id}_count", "Count attempt", set: count, to: "if #{count} = null then 1 else #{count} + 1"
            decide :"#{id}_exhausted?", "Out of attempts?" do
              branch "Yes", if: "#{count} >= #{attempts}" do
                instance_exec(&give_up)
              end
              otherwise "No" do
                wait_for :"#{id}_backoff", timer(wait)
                go_to id
              end
            end
          end
        end
      end

      # A saga: steps that each say how to undo themselves, and a promise that
      # if any of them throws a BPMN error, every step completed so far is
      # undone before the `on_failure` path is taken.
      #
      #   saga :bookings, on_failure: -> { finish :trip_not_booked } do
      #     task :book_flight, undo: :cancel_flight
      #     task :book_hotel,  undo: :cancel_hotel
      #     task :charge_card
      #   end
      #
      # Expands to: a subprocess; a compensation boundary event and handler per
      # undoable step; an interrupting error event subprocess holding a
      # compensation throw event and a script task that records the rollback;
      # and an exclusive gateway after the subprocess that reads the record.
      #
      # The rollback has to live inside the subprocess, because an interrupted
      # scope's steps can no longer be compensated; and it reports through a
      # variable rather than by rethrowing, because on Zeebe an error thrown
      # from an interrupting event subprocess is not caught by a boundary event
      # on the scope it interrupted. Both were found by running it, which is
      # the argument for this being library code.
      def saga(id, name = nil, on_failure:, &block)
        flag = "#{id}_rolled_back"
        scope id, *name do
          instance_exec(&block)
          whenever error, :"#{id}_rollback", "Roll back" do
            compensate :"#{id}_undo_all"
            script :"#{id}_mark_rolled_back", "Record rollback", set: flag, to: "true"
          end
        end
        decide :"#{id}_rolled_back?", "Rolled back?" do
          branch "Yes", if: "#{flag} = true", &on_failure
          otherwise "No"
        end
      end

      # A step whose worker is written right here. The block is the body of
      # a Busybee::Worker's `perform`: its keyword parameters name the process
      # variables it reads (required ones are required of the job), and the
      # Hash it returns becomes process variables.
      #
      #   run :price_order do |items:, coupon: nil|
      #     { total: Pricing.total(items, coupon) }
      #   end
      #
      # Expands to: a service task, and a generated Busybee::Worker subclass
      # with job type "<process id>.<step id>", listed in `Workflow.workers`
      # so that one command can run everything a workflow needs. The control
      # flow stays declarative and compiles to BPMN; only the leaves are Ruby.
      def run(id, name = nil, input: {}, output: {}, &body)
        type = "#{self.class.process_id}.#{id}"
        reads = body.parameters.select { |kind, _| %i[keyreq key].include?(kind) }
        worker = Class.new(Busybee::Worker) do
          job_type type
          strict_outputs false
          reads.each { |kind, key| variable key, required: kind == :keyreq, define_accessor: false }
          define_method(:perform) do
            given = reads.filter_map { |_, key| [key, variables[key.to_s]] unless variables[key.to_s].nil? }
            instance_exec(**given.to_h, &body)
          end
        end
        self.class.inline_workers << worker
        task id, *name, worker: worker, input: input, output: output
      end

      # A human decision. Carry on if approved; otherwise take the block.
      #
      #   approval :manager_sign_off, by: "managers", form: "sign-off" do
      #     task :notify_requester
      #     finish :request_declined
      #   end
      #
      # Expands to: a user task and an exclusive gateway.
      def approval(id, name = nil, by:, form: nil, &declined)
        flag = "#{id}_approved"
        user_task id, *name, candidate_groups: by, form: form, output: { flag => "approved" }
        decide :"#{id}_approved?", "Approved?" do
          branch "Yes", if: "#{flag} = true"
          otherwise "No", &declined
        end
      end
    end
  end
end
