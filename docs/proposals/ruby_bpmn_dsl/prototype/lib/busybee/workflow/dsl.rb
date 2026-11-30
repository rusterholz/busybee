# frozen_string_literal: true

module Busybee
  class Workflow
    # Layer 1: the vocabulary. Every method here records exactly one BPMN
    # construct into the block tree and nothing else, so the diagram you get is
    # never a surprise. The methods run with `self` set to an instance of the
    # workflow class, so a workflow's own `def`s are usable as reusable pieces.
    module DSL
      # ---- Events: what a step waits for, throws, or is interrupted by ------

      def message(name, key: nil) = event_def(:message, name, key: key)
      def signal(name) = event_def(:signal, name)
      def error(code = nil) = event_def(:error, code)
      def escalation(code = nil) = event_def(:escalation, code)

      # timer("PT30S") waits a duration; timer(date: "...") until a moment;
      # timer(cycle: "R3/PT1H") repeats (non-interrupting handlers, timer starts).
      def timer(duration = nil, date: nil, cycle: nil)
        form, value = { duration: duration, date: date, cycle: cycle }.compact.first
        event_def(:timer, value, form: form)
      end

      # ---- Start and end ----------------------------------------------------

      # Optional: a flow that doesn't begin with `start` gets a plain one.
      def start(*args, on: nil)
        id, name = step_args(args, default_id: "start", derive_name: false)
        add Tree::Step.new(node(id, :start_event, name, event: on))
      end

      # An end event. Whatever branch or handler it sits in simply stops there:
      # this is the guard clause, the early exit.
      def finish(*args, error: nil, terminate: false)
        id, name = step_args(args, default_id: "end", derive_name: false)
        event = error && self.error(error)
        add Tree::Step.new(node(id, :end_event, name, event: event, terminate: terminate))
      end

      # ---- Activities -------------------------------------------------------

      # A service task: a job for a worker. `type:` defaults to the step id, or
      # comes from a Busybee::Worker class given as `worker:` (or in place of
      # the id). `input:` and `output:` are { target => FEEL source } mappings.
      def task(*args, worker: nil, type: nil, retries: 3, headers: {}, input: {}, output: {}, each: nil,
               undo: nil, &block)
        worker, args = args.first, args.drop(1) if args.first.is_a?(Class)
        args.unshift(worker.job_type.to_sym) if worker && !args.first.is_a?(Symbol)
        id, name = step_args(args)
        step = add Tree::Step.new(node(id, :service_task, name,
                                       task_type: (type || worker&.job_type || id).to_s, retries: retries,
                                       headers: headers, worker: worker, multi_instance: each && looping(**each),
                                       **io(input, output))), &block
        within(:activity, step) { undo_with(*Array(undo)) } if undo
        step
      end

      def user_task(*args, assignee: nil, candidate_groups: nil, form: nil, input: {}, output: {}, &)
        id, name = step_args(args)
        add Tree::Step.new(node(id, :user_task, name, assignee: assignee, candidate_groups: candidate_groups,
                                                      form: form, **io(input, output))), &
      end

      # A FEEL expression evaluated by the engine itself; no worker involved.
      def script(*args, set:, to:)
        id, name = step_args(args)
        add Tree::Step.new(node(id, :script_task, name, expression: Feel.expr(to), result: set.to_s))
      end

      # A call activity: run another process as a child and wait for it.
      def call(*args, process:, input: {}, output: {}, propagate_all: false, &)
        id, name = step_args(args)
        called = process.respond_to?(:process_id) ? process.process_id : process.to_s
        add Tree::Step.new(node(id, :call_activity, name, called_process: called,
                                                          propagate_all: propagate_all, **io(input, output))), &
      end

      # An embedded subprocess. Inside the block, `on <event>` attaches a
      # boundary event to the whole group, which is how several steps share one
      # error handler or one deadline.
      def scope(*args, each: nil, input: {}, output: {}, &block)
        id, name = step_args(args)
        body = Tree::Sequence.new
        step = Tree::Scope.new(node(id, :sub_process, name, multi_instance: each, **io(input, output)), body)
        add step
        within(:flow, body, owner: step, &block)
        step
      end

      # A multi-instance subprocess: run the block once per element.
      #   each :check_availability, in: "order.items", as: :item, collect: "item", into: :checked do
      def each(*args, as:, collect: nil, into: nil, sequential: false, **opts, &)
        scope(*args, each: looping(as: as, collect: collect, into: into, sequential: sequential, **opts), &)
      end

      # An event subprocess: something that can happen at any point while the
      # enclosing scope is running.
      def whenever(event, *args, interrupting: true, &block)
        id, name = step_args(args, default_id: "on_#{event_slug(event)}")
        body = Tree::Sequence.new
        step = Tree::Scope.new(node(id, :sub_process, name, triggered_by: event, interrupting: interrupting), body)
        add step
        within(:flow, body, owner: nil, &block)
        step
      end

      # ---- Compensation -----------------------------------------------------

      # Inside a task's block: the task that reverses this one, should the work
      # need undoing later. Takes the same arguments as `task`. In BPMN this is
      # a compensation boundary event and its handler.
      def undo_with(*, **)
        kind, host = context
        raise Misplaced, "`undo_with` belongs inside the block of the task it undoes" unless kind == :activity

        body = Tree::Sequence.new
        within(:flow, body) { task(*, **) }
        body.items.first.node.props[:compensation] = true
        boundary = node("#{host.node.id}_undo", :boundary_event, nil, event: event_def(:compensate, nil),
                                                                      interrupting: true)
        boundary.attached_to = host.node.id
        host.handlers << Tree::Handler.new(node: boundary, body: body, interrupting: true)
      end

      # Run the undo task of every step completed so far in this scope.
      def compensate(*args)
        id, name = step_args(args, default_id: "compensate", derive_name: false)
        add Tree::Step.new(node(id, :intermediate_throw_event, name, event: event_def(:compensate, nil)))
      end

      # ---- Waiting ----------------------------------------------------------

      # An intermediate catch event: park here until the message, timer or
      # signal arrives.   wait_for :payment, message("payment_received", key: "order.id")
      def wait_for(*args, input: {}, output: {})
        event = args.find { |a| a.is_a?(Model::EventDef) } or raise ArgumentError, "wait_for needs an event"
        id, name = step_args(args - [event], default_id: "wait_for_#{event_slug(event)}")
        add Tree::Step.new(node(id, :intermediate_catch_event, name, event: event, **io(input, output)))
      end

      # ---- Gateways ---------------------------------------------------------

      # Exclusive gateway: take the first `branch if:` that holds, else
      # `otherwise`. Branches that don't end in `finish` or `go_to` flow on to
      # whatever follows the block. `merge:` asks for an explicit merge gateway.
      def decide(*args, merge: nil, &)
        split(:exclusive, :exclusive_gateway, args, merge, &)
      end

      # Parallel gateway: run every `branch` at once, then wait for all of them.
      def parallel(*args, join: nil, &)
        split(:parallel, :parallel_gateway, args, join, derive_name: false, &)
      end

      # Inclusive gateway: run every `branch if:` that holds, then wait for those.
      def any_of(*args, join: nil, &)
        split(:inclusive, :inclusive_gateway, args, join, &)
      end

      # Event-based gateway: wait for whichever `on <event>` happens first.
      def first_of(*args, &)
        split(:event_based, :event_based_gateway, args, nil, derive_name: false, &)
      end

      def branch(label = nil, **opts, &)
        add_branch(label, condition: opts[:if] && Feel.expr(opts[:if]), &)
      end

      def otherwise(label = nil, &)
        add_branch(label, default: true, &)
      end

      # A bare gateway, for graphs that blocks can't express. Reach it with
      # `go_to`, leave it by falling through or with more `go_to`s.
      def gateway(id, kind = :exclusive, name = nil)
        add Tree::Step.new(node(id, :"#{kind}_gateway", name))
      end

      # ---- Loops and jumps --------------------------------------------------

      # Do the block, then test: leave when the condition holds, else go again.
      def repeat(*args, again: nil, done: nil, **opts, &block)
        id, name = step_args(args)
        body = Tree::Sequence.new
        add Tree::Loop.new(body: body, gateway: node(id, :exclusive_gateway, name, label: :corner),
                           exit_condition: Feel.expr(opts.fetch(:until)), labels: { again: again, done: done })
        within(:flow, body, &block)
      end

      # The escape hatch. BPMN is a graph, and some graphs aren't nests of
      # blocks; this draws one sequence flow from here to any labelled step in
      # the same scope, forwards or backwards.
      def go_to(target)
        add Tree::Jump.new(target.to_s.delete_suffix("?"))
      end

      # ---- Handlers ---------------------------------------------------------

      # "If this happens here." Inside an activity's block it is a boundary
      # event on that activity; inside `first_of` it is one of the events being
      # raced. A handler that reaches its end rejoins the flow after the
      # activity, like a `rescue` clause; one that ends in `finish` doesn't.
      def on(event, *args, interrupting: true, &block)
        kind, target, opts = context
        return add_event_arm(event, args, &block) if kind == :split && target.kind == :event_based

        host = kind == :activity ? target : opts[:owner]
        raise Misplaced, "`on` belongs inside a task's or scope's block, or inside first_of" unless host

        id, name = step_args(args, default_id: "#{host.node.id}_on_#{event_slug(event)}", derive_name: false)
        body = Tree::Sequence.new
        boundary = node(id, :boundary_event, name, event: event, interrupting: interrupting)
        boundary.attached_to = host.node.id
        host.handlers << Tree::Handler.new(node: boundary, body: body, interrupting: interrupting)
        within(:flow, body, &block) if block
      end

      private

      def contexts = (@contexts ||= [])
      def context = contexts.last

      def within(kind, target, **opts, &block)
        contexts.push([kind, target, opts])
        instance_exec(&block) if block
      ensure
        contexts.pop
      end

      def sequence
        kind, target = context
        return target if kind == :flow

        where = kind == :split ? "a gateway block; wrap them in `branch do ... end`" : "a task's block; use `on ... do`"
        raise Misplaced, "steps can't go directly inside #{where}"
      end

      def add(step, &block)
        sequence << step
        within(:activity, step, &block) if block
        step
      end

      def split(kind, type, args, closer, derive_name: true, &)
        id, name = step_args(args, default_id: -> { auto_id(kind) }, derive_name: derive_name)
        fragment = Tree::Split.new(kind: kind, gateway: node(id, type, name), close_with: closer_spec(closer))
        sequence << fragment
        within(:split, fragment, &)
        fragment
      end

      def add_branch(label, condition: nil, default: false, &block)
        kind, fragment = context
        raise Misplaced, "`branch` and `otherwise` belong inside decide, parallel or any_of" unless kind == :split

        branch = Tree::Branch.new(body: Tree::Sequence.new, label: label, condition: condition, default: default)
        fragment.branches << branch
        within(:flow, branch.body, &block)
      end

      def add_event_arm(event, args, &block)
        _, fragment = context
        id, name = step_args(args, default_id: "#{fragment.gateway.id}_#{event_slug(event)}", derive_name: false)
        branch = Tree::Branch.new(body: Tree::Sequence.new)
        branch.body << Tree::Step.new(node(id, :intermediate_catch_event, name, event: event))
        fragment.branches << branch
        within(:flow, branch.body, &block)
      end

      def node(id, type, name, **props) = Model::Node.new(id: id, type: type, name: name, **props)

      # Multi-instance settings, as given to `each` or to `task ..., each: {}`.
      def looping(as:, collect: nil, into: nil, sequential: false, **opts)
        { in: Feel.expr(opts.fetch(:in)), as: as, collect: collect && Feel.expr(collect), into: into,
          sequential: sequential }
      end

      def event_def(kind, name, **options) = Model::EventDef.new(kind: kind, name: name, options: options.compact)

      def event_slug(event) = [event.kind, event.name].compact.join("_").downcase.gsub(/[^a-z0-9]+/, "_")

      def io(input, output)
        { inputs: input.map { |target, source| [target.to_s, Feel.expr(source)] },
          outputs: output.map { |target, source| [target.to_s, Feel.expr(source)] } }
      end

      # Steps take an optional Symbol id and an optional String name, in that
      # order. A trailing `?` on the id (decide :in_stock?) is dropped from the
      # id and kept in the derived name, so gateways read as questions.
      def step_args(args, default_id: nil, derive_name: true)
        id = args.find { |a| a.is_a?(Symbol) }
        name = args.find { |a| a.is_a?(String) }
        default_id = default_id.call if default_id.respond_to?(:call) && id.nil?
        raise ArgumentError, "this step needs an id, e.g. `task :charge_card`" unless id || default_id

        name = id.to_s.tr("_", " ").gsub(/\b[a-z]/, &:upcase) if name.nil? && id && derive_name
        [(id || default_id).to_s.delete_suffix("?"), name]
      end

      def closer_spec(value)
        id, name = Array(value)
        { id: id&.to_s, name: name }.compact
      end

      def auto_id(kind)
        @auto_ids ||= Hash.new(0)
        "#{kind}_#{@auto_ids[kind] += 1}"
      end
    end
  end
end
