# frozen_string_literal: true

module Busybee
  class Workflow
    # What the DSL records: the block structure exactly as it was written. The
    # compiler walks this tree to produce the graph, and the layout walks the
    # same tree to place shapes, which is why a structured workflow gets a tidy
    # diagram without any general graph-layout algorithm.
    module Tree
      # Geometry the layout fills in. A fragment advances the line it sits on
      # by `w` and reaches `up` above and `down` below it. Dead-end rows (a
      # branch or handler that ends in `finish`) don't hold the line up: they
      # `hang` beneath it as [reach, top, bottom], and whatever comes next may
      # sit above them if it fits.
      class Fragment
        attr_accessor :w, :up, :down, :hang, :rows

        def span = [w, hang ? hang[0] : 0].max
        def depth = [down, hang ? hang[2] : 0].max

        # The node a flow entering this fragment lands on, when that is knowable
        # from the syntax alone. A loop's back edge needs it.
        def entry_node = nil

        # A merge or join gateway the compiler had to materialize at this
        # fragment's right-hand end.
        attr_accessor :closer
      end

      # Statements in order: each one's exits feed the next one's entry.
      class Sequence < Fragment
        attr_reader :items

        def initialize(items = [])
          super()
          @items = items
        end

        def <<(item)
          items << item
          self
        end

        def entry_node = items.first&.entry_node
        def visible = items.reject { |i| i.is_a?(Jump) }
        def jump_only? = items.any? && visible.empty?
      end

      # A boundary event on an activity, and the path that leaves it. `live`
      # says whether that path rejoins the flow after the activity.
      class Handler
        attr_reader :node, :body, :interrupting
        attr_accessor :live, :at, :offset

        def initialize(node:, body:, interrupting:)
          @node = node
          @body = body
          @interrupting = interrupting
        end
      end

      # A single flow node, with any boundary-event handlers attached to it.
      class Step < Fragment
        attr_reader :node, :handlers

        def initialize(node)
          super()
          @node = node
          @handlers = []
        end

        def entry_node = node
      end

      # An embedded subprocess: a node that is also a scope with its own body.
      # `inner` is the body bracketed by the implicit start and end events, built
      # by the compiler once it knows whether the body reaches its end.
      class Scope < Step
        attr_reader :body
        attr_accessor :inner, :model

        def initialize(node, body)
          super(node)
          @body = body
        end
      end

      # One arm of a gateway. `live` says whether it flows on past the block.
      class Branch
        attr_reader :label, :condition, :default, :body
        attr_accessor :live, :offset, :row_y

        def initialize(body:, label: nil, condition: nil, default: false)
          @label = label
          @condition = condition
          @default = default
          @body = body
        end
      end

      # A gateway and its arms. `kind` is :exclusive, :parallel, :inclusive or
      # :event_based. `close_with` names the join or merge gateway, when the
      # author wants to choose its id and label.
      class Split < Fragment
        attr_reader :kind, :gateway, :branches, :close_with

        def initialize(kind:, gateway:, close_with: {})
          super()
          @kind = kind
          @gateway = gateway
          @branches = []
          @close_with = close_with
        end

        def entry_node = gateway
      end

      # A post-tested loop: run the body, then leave when `exit_condition` holds,
      # otherwise go round again. `entry` is the node the back edge returns to.
      class Loop < Fragment
        attr_reader :body, :gateway, :exit_condition, :labels
        attr_accessor :entry, :entry_gateway

        def initialize(body:, gateway:, exit_condition:, labels: {})
          super()
          @body = body
          @gateway = gateway
          @exit_condition = exit_condition
          @labels = labels
        end

        def entry_node = entry_gateway || body.entry_node
      end

      # The escape hatch: a sequence flow from wherever we are to a labelled step.
      class Jump < Fragment
        attr_reader :target

        def initialize(target)
          super()
          @target = target.to_s
        end
      end
    end
  end
end
