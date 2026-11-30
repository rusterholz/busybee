# frozen_string_literal: true

module Busybee
  class Workflow
    # The compile target: a plain graph of flow nodes and sequence flows, grouped
    # into scopes (the process itself, and one per embedded subprocess). Nothing
    # in here knows about the DSL. The XML emitter, the validator and the edge
    # router all read this and only this.
    module Model
      # What an event waits for or throws. Built by the DSL's `message(...)`,
      # `timer(...)`, `error(...)`, `signal(...)` and `escalation(...)` helpers.
      EventDef = Struct.new(:kind, :name, :options, keyword_init: true) do
        def key
          [kind, name, options.sort_by { |k, _| k.to_s }]
        end
      end

      # One BPMN flow node. `props` holds everything type-specific (job type,
      # headers, io mappings, event definition, multi-instance settings...).
      class Node
        attr_reader :id, :type, :props
        attr_accessor :name, :attached_to, :scope, :shape

        def initialize(id:, type:, name: nil, attached_to: nil, **props)
          @id = id.to_s
          @type = type
          @name = name
          @attached_to = attached_to
          @props = props
        end

        def gateway? = type.to_s.end_with?("_gateway")
        def event? = type.to_s.end_with?("_event")
        def end_event? = type == :end_event
        def sub_process? = type == :sub_process
      end

      # One sequence flow. `via` and `route` are layout hints left by the
      # compiler (which branch row an otherwise node-less flow runs along,
      # whether it is a loop's back edge or a go_to); they never reach the XML's
      # semantic half.
      Flow = Struct.new(:id, :source, :target, :condition, :name, :via, :route, :waypoints, :label_at,
                        keyword_init: true)

      # A container of nodes and flows: the process root, or an embedded
      # subprocess. BPMN sequence flows may not cross a scope boundary, which is
      # why flows are stored per scope and why `go_to` is checked against it.
      class Scope
        attr_reader :owner, :parent, :nodes, :flows, :associations, :children
        attr_accessor :channels

        def initialize(owner: nil, parent: nil)
          @owner = owner
          @parent = parent
          @nodes = []
          @flows = []
          @associations = []
          @children = {}
          @channels = 0
          parent.children[owner.id] = self if parent
        end

        def each_scope(&block)
          yield self
          children.each_value { |c| c.each_scope(&block) }
        end
      end

      # A whole deployable process, with the definitions-level elements
      # (messages, errors, signals, escalations) that nodes point at by id.
      class Process
        attr_reader :id, :name, :root, :nodes_by_id, :catalog

        def initialize(id:, name:)
          @id = id
          @name = name
          @root = Scope.new
          @nodes_by_id = {}
          @flow_ids = Hash.new(0)
          # kind => { EventDef#key => [xml id, EventDef] }
          @catalog = Hash.new { |h, k| h[k] = {} }
        end

        def add_node(node, scope)
          raise DuplicateId, "step id :#{node.id} is used twice in #{id}" if nodes_by_id.key?(node.id)
          raise DuplicateId, "step id :#{node.id} is also the process id; BPMN ids are document-wide" if node.id == id

          node.scope = scope
          nodes_by_id[node.id] = node
          scope.nodes << node
          register(node.props[:event]) if node.props[:event]
          node
        end

        def add_flow(scope, source:, target:, **attrs)
          base = "Flow_#{source}_#{target}"
          n = (@flow_ids[base] += 1)
          flow = Flow.new(id: n == 1 ? base : "#{base}_#{n}", source: source.to_s, target: target.to_s, **attrs)
          scope.flows << flow
          flow
        end

        # The id of the <bpmn:message> / <bpmn:error> / ... element for an event
        # definition. Two events on the same message and correlation key share one.
        def ref_for(event)
          catalog[event.kind][event.key]&.first
        end

        def all_flows = enum_for(:each_flow).to_a
        def each_flow(&) = root.each_scope { |s| s.flows.each(&) }

        private

        REFERENCED = { message: "Message", error: "Error", signal: "Signal", escalation: "Escalation" }.freeze

        def register(event)
          prefix = REFERENCED[event.kind]
          return if prefix.nil? || event.name.nil?

          entries = catalog[event.kind]
          return if entries.key?(event.key)

          base = "#{prefix}_#{event.name.to_s.gsub(/[^A-Za-z0-9_]/, '_')}"
          taken = entries.values.map(&:first)
          id = base
          id = "#{base}_#{taken.size + 1}" while taken.include?(id)
          entries[event.key] = [id, event]
        end
      end
    end
  end
end
