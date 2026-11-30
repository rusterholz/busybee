# frozen_string_literal: true

module Busybee
  class Workflow
    # Turns the block tree into the graph. This is where nested blocks meet
    # cross-referenced XML, and the whole trick is one idea: every fragment is
    # handed the set of flows currently dangling (the frontier), wires them to
    # whatever it begins with, and hands back the set left dangling when it's
    # done. A task leaves one. A decision leaves one per branch that didn't
    # end. `finish` and `go_to` leave none. Joins, early exits, loops and
    # rescue-style handlers all fall out of that, with no cursor to move.
    class Compiler
      # A sequence flow that has a source but not yet a target.
      Pending = Struct.new(:source, :condition, :name, :default, :via, keyword_init: true)

      # The dangling flows at one point in the walk. `origin` is the fragment
      # that produced more than one of them, which is where a merge gateway
      # belongs if the next step turns out to need one.
      class Frontier
        include Enumerable

        attr_reader :pendings, :origin

        def initialize(pendings = [], origin: nil)
          @pendings = pendings
          @origin = origin
        end

        def self.none = new
        def self.of(node) = new([Pending.new(source: node.id)])

        def each(&) = pendings.each(&)
        def size = pendings.size
        def empty? = pendings.empty?
        def join(other, origin:) = Frontier.new(pendings + other.pendings, origin: origin)
      end

      # Several flows arriving at one of these would each be waited for, so a
      # frontier of alternatives has to be merged into one flow first.
      WAITS_FOR_ALL_INCOMING = %i[parallel_gateway inclusive_gateway].freeze

      def initialize(tree, process_id:, name:)
        @tree = tree
        @process = Model::Process.new(id: process_id, name: name)
      end

      def compile
        first = @tree.items.first
        @tree.items.unshift(step(:start_event, "start")) unless first.is_a?(Tree::Step) && start?(first.node)

        open = emit(@tree, Frontier.none, @process.root)
        unless open.empty?
          @tree << (stop = step(:end_event, "end"))
          emit(stop, open, @process.root)
        end

        Validator.new(@process).validate!
        @process
      end

      private

      def emit(fragment, frontier, scope)
        case fragment
        when Tree::Sequence then fragment.items.reduce(frontier) { |open, item| emit(item, open, scope) }
        when Tree::Scope then emit_scope(fragment, frontier, scope)
        when Tree::Step then emit_step(fragment, frontier, scope)
        when Tree::Split then emit_split(fragment, frontier, scope)
        when Tree::Loop then emit_loop(fragment, frontier, scope)
        when Tree::Jump then emit_jump(fragment, frontier, scope)
        end
      end

      def emit_step(fragment, frontier, scope)
        node = @process.add_node(fragment.node, scope)
        # A start event has nothing flowing into it; it adds itself to whatever
        # is already open, so two message starts can lead into the same step.
        return frontier.join(Frontier.of(node), origin: fragment) if start?(node)

        connect(frontier, node, scope)
        with_handlers(fragment, node.end_event? ? Frontier.none : Frontier.of(node), scope)
      end

      def emit_scope(fragment, frontier, scope)
        node = @process.add_node(fragment.node, scope)
        fragment.model = inner = Model::Scope.new(owner: node, parent: scope)
        event_subprocess = node.props[:triggered_by]
        connect(frontier, node, scope) unless event_subprocess

        begins = step(:start_event, "#{node.id}_start", event: event_subprocess,
                                                        interrupting: node.props[:interrupting])
        fragment.inner = Tree::Sequence.new([begins, *fragment.body.items])
        open = emit(fragment.inner, Frontier.none, inner)
        unless open.empty?
          fragment.inner << (stop = step(:end_event, "#{node.id}_end"))
          emit(stop, open, inner)
        end

        # An event subprocess sits beside the flow, not in it.
        return frontier if event_subprocess

        with_handlers(fragment, Frontier.of(node), scope)
      end

      # Boundary events. An interrupting handler that runs off its end rejoins
      # the flow after its activity; a non-interrupting one is a second token,
      # so it gets its own end rather than doubling up the main path.
      def with_handlers(fragment, exits, scope)
        fragment.handlers.each do |handler|
          @process.add_node(handler.node, scope)
          next undo(handler, scope) if handler.node.props[:event].kind == :compensate

          open = emit(handler.body, Frontier.of(handler.node), scope)
          handler.live = handler.interrupting && !open.empty?
          if handler.interrupting
            exits = exits.join(open, origin: fragment)
          elsif !open.empty?
            handler.body << (stop = step(:end_event, "#{handler.node.id}_end"))
            emit(stop, open, scope)
          end
        end
        exits
      end

      # A compensation handler isn't in the flow at all: nothing leads to it
      # and nothing leaves it. It hangs off its boundary event by an association.
      def undo(handler, scope)
        task = @process.add_node(handler.body.items.first.node, scope)
        scope.associations << Model::Flow.new(id: "Association_#{handler.node.id}", source: handler.node.id,
                                              target: task.id)
        handler.live = false
      end

      def emit_split(fragment, frontier, scope)
        gateway = @process.add_node(fragment.gateway, scope)
        connect(frontier, gateway, scope)

        exits = fragment.branches.map do |branch|
          from_gateway = Pending.new(source: gateway.id, condition: branch.condition, name: branch.label,
                                     default: branch.default, via: branch)
          emit(branch.body, Frontier.new([from_gateway]), scope).tap { |open| branch.live = !open.empty? }
        end

        if WAITS_FOR_ALL_INCOMING.include?(gateway.type)
          close_with_join(fragment, exits.reject(&:empty?), scope)
        else
          open = Frontier.new(exits.flat_map(&:pendings), origin: fragment)
          fragment.close_with[:id] && open.size > 1 ? merge(open, scope) : open
        end
      end

      def close_with_join(fragment, live, scope)
        return Frontier.none if live.empty?
        return live.first if live.one? && !fragment.close_with[:id]

        join = Model::Node.new(id: fragment.close_with[:id] || "#{fragment.gateway.id}_join",
                               type: fragment.gateway.type, name: fragment.close_with[:name])
        @process.add_node(join, scope)
        live.each { |open| connect(open, join, scope) }
        fragment.closer = join
        Frontier.of(join)
      end

      def emit_loop(fragment, frontier, scope)
        entry = fragment.body.entry_node
        raise InvalidWorkflow, "repeat :#{fragment.gateway.id} has nothing in it to repeat" unless entry

        # The back edge needs somewhere to land. An activity can take a second
        # incoming flow directly; anything else gets a merge gateway in front.
        if entry.gateway? || entry.event?
          entry = fragment.entry_gateway = Model::Node.new(id: "#{fragment.gateway.id}_again",
                                                           type: :exclusive_gateway)
          @process.add_node(entry, scope)
          connect(frontier, entry, scope)
          frontier = Frontier.of(entry)
        end
        fragment.entry = entry

        open = emit(fragment.body, frontier, scope)
        gateway = @process.add_node(fragment.gateway, scope)
        connect(open, gateway, scope)
        back = @process.add_flow(scope, source: gateway.id, target: entry.id, name: fragment.labels[:again],
                                        route: fragment)
        gateway.props[:default_flow] = back.id
        Frontier.new([Pending.new(source: gateway.id, condition: fragment.exit_condition,
                                  name: fragment.labels[:done])])
      end

      def emit_jump(fragment, frontier, scope)
        raise InvalidWorkflow, "go_to :#{fragment.target} can never be reached" if frontier.empty?

        frontier.each { |pending| flow(scope, pending, fragment.target, route: :jump) }
        scope.channels += 1
        Frontier.none
      end

      def connect(frontier, node, scope)
        frontier = merge(frontier, scope) if frontier.size > 1 && WAITS_FOR_ALL_INCOMING.include?(node.type)
        frontier.each { |pending| flow(scope, pending, node.id) }
      end

      # Materialize an exclusive merge gateway at the end of the fragment the
      # alternatives came from, and carry on with its single outgoing flow.
      def merge(frontier, scope)
        origin = frontier.origin
        named = origin.is_a?(Tree::Split) ? origin.close_with : {}
        gateway = Model::Node.new(id: named[:id] || "#{origin.entry_node.id}_merge", type: :exclusive_gateway,
                                  name: named[:name])
        @process.add_node(gateway, scope)
        frontier.each { |pending| flow(scope, pending, gateway.id) }
        origin.closer = gateway
        Frontier.of(gateway)
      end

      def flow(scope, pending, target, route: nil)
        made = @process.add_flow(scope, source: pending.source, target: target, condition: pending.condition,
                                        name: pending.name, via: pending.via, route: route)
        @process.nodes_by_id[pending.source].props[:default_flow] = made.id if pending.default
        made
      end

      def step(type, id, **props) = Tree::Step.new(Model::Node.new(id: id, type: type, **props))
      def start?(node) = node.type == :start_event
    end
  end
end
