# frozen_string_literal: true

module Busybee
  class Workflow
    # Writes the graph out as BPMN 2.0 XML with Zeebe extensions, in the shape
    # Camunda Modeler itself writes, followed by the diagram section. This is
    # the only place that knows XML element names; the cross-references that
    # make BPMN awkward by hand (incoming/outgoing, default flows, messageRef,
    # attachedToRef) are all derived here from the graph.
    class Xml
      NAMESPACES = {
        "xmlns:bpmn" => "http://www.omg.org/spec/BPMN/20100524/MODEL",
        "xmlns:bpmndi" => "http://www.omg.org/spec/BPMN/20100524/DI",
        "xmlns:dc" => "http://www.omg.org/spec/DD/20100524/DC",
        "xmlns:di" => "http://www.omg.org/spec/DD/20100524/DI",
        "xmlns:zeebe" => "http://camunda.org/schema/zeebe/1.0",
        "xmlns:xsi" => "http://www.w3.org/2001/XMLSchema-instance"
      }.freeze
      EXPRESSION = { "xsi:type" => "bpmn:tFormalExpression" }.freeze
      TIMER_FORMS = { duration: "bpmn:timeDuration", date: "bpmn:timeDate", cycle: "bpmn:timeCycle" }.freeze

      def initialize(process)
        @process = process
        @lines = []
        @depth = 0
      end

      def render
        @lines << %(<?xml version="1.0" encoding="UTF-8"?>)
        tag("bpmn:definitions", **NAMESPACES, id: "Definitions_#{@process.id}",
                                targetNamespace: "http://bpmn.io/schema/bpmn",
                                exporter: "Busybee", exporterVersion: "prototype") do
          catalog
          tag("bpmn:process", id: @process.id, name: @process.name, isExecutable: "true") { scope(@process.root) }
          diagram if @process.root.nodes.all?(&:shape)
        end
        "#{@lines.join("\n")}\n"
      end

      private

      # ---- Definitions-level elements that events refer to by id ------------

      def catalog
        @process.catalog[:message].each_value do |id, event|
          tag("bpmn:message", id: id, name: event.name) do
            key = event.options[:key] or next
            tag("bpmn:extensionElements") { tag("zeebe:subscription", correlationKey: Feel.expr(key)) }
          end
        end
        @process.catalog[:error].each_value { |id, e| tag("bpmn:error", id: id, name: e.name, errorCode: e.name) }
        @process.catalog[:signal].each_value { |id, e| tag("bpmn:signal", id: id, name: e.name) }
        @process.catalog[:escalation].each_value do |id, e|
          tag("bpmn:escalation", id: id, name: e.name, escalationCode: e.name)
        end
      end

      # ---- Flow nodes and sequence flows ------------------------------------

      def scope(scope)
        scope.nodes.each { |node| flow_node(node, scope) }
        scope.flows.each do |flow|
          tag("bpmn:sequenceFlow", id: flow.id, name: flow.name, sourceRef: flow.source, targetRef: flow.target) do
            tag("bpmn:conditionExpression", flow.condition, **EXPRESSION) if flow.condition
          end
        end
        scope.associations.each do |link|
          tag("bpmn:association", id: link.id, associationDirection: "One", sourceRef: link.source,
                                  targetRef: link.target)
        end
      end

      def flow_node(node, scope)
        props = node.props
        tag("bpmn:#{camelize(node.type)}", id: node.id, name: node.name, default: props[:default_flow],
                                           attachedToRef: node.attached_to,
                                           isForCompensation: (true if props[:compensation]),
                                           cancelActivity: (false if boundary?(node) && !props[:interrupting]),
                                           triggeredByEvent: (true if props[:triggered_by]),
                                           isInterrupting: (false if props[:interrupting] == false && start?(node))) do
          extensions(node)
          scope.flows.each { |f| tag("bpmn:incoming", f.id) if f.target == node.id }
          scope.flows.each { |f| tag("bpmn:outgoing", f.id) if f.source == node.id }
          event_definition(node) if node.event?
          multi_instance(props[:multi_instance]) if props[:multi_instance]
          scope(scope.children.fetch(node.id)) if node.sub_process?
        end
      end

      def extensions(node)
        props = node.props
        tag("bpmn:extensionElements") do
          case node.type
          when :service_task
            tag("zeebe:taskDefinition", type: props[:task_type], retries: props[:retries])
            tag("zeebe:taskHeaders") { props[:headers].each { |k, v| tag("zeebe:header", key: k, value: v) } }
          when :user_task
            tag("zeebe:userTask")
            tag("zeebe:assignmentDefinition", assignee: props[:assignee], candidateGroups: props[:candidate_groups])
            tag("zeebe:formDefinition", formId: props[:form]) if props[:form]
          when :script_task then tag("zeebe:script", expression: props[:expression], resultVariable: props[:result])
          when :call_activity
            tag("zeebe:calledElement", processId: props[:called_process],
                                       propagateAllChildVariables: props[:propagate_all])
          end
          tag("zeebe:ioMapping") do
            props[:inputs]&.each { |target, source| tag("zeebe:input", source: source, target: target) }
            props[:outputs]&.each { |target, source| tag("zeebe:output", source: source, target: target) }
          end
        end
      end

      def event_definition(node)
        return tag("bpmn:terminateEventDefinition", id: "#{node.id}_def") if node.props[:terminate]

        event = node.props[:event] or return
        ref = @process.ref_for(event)
        case event.kind
        when :timer
          tag("bpmn:timerEventDefinition", id: "#{node.id}_def") do
            tag(TIMER_FORMS.fetch(event.options[:form]), event.name, **EXPRESSION)
          end
        else
          tag("bpmn:#{event.kind}EventDefinition", :id => "#{node.id}_def", "#{event.kind}Ref" => ref)
        end
      end

      def multi_instance(each)
        tag("bpmn:multiInstanceLoopCharacteristics", isSequential: (true if each[:sequential])) do
          tag("bpmn:extensionElements") do
            tag("zeebe:loopCharacteristics", inputCollection: each[:in], inputElement: each[:as],
                                             outputCollection: each[:into], outputElement: each[:collect])
          end
        end
      end

      # ---- The diagram ------------------------------------------------------

      def diagram
        tag("bpmndi:BPMNDiagram", id: "BPMNDiagram_1") do
          tag("bpmndi:BPMNPlane", id: "BPMNPlane_1", bpmnElement: @process.id) do
            @process.root.each_scope do |scope|
              scope.nodes.each { |node| shape(node) }
              (scope.flows + scope.associations).each { |flow| edge(flow) }
            end
          end
        end
      end

      def shape(node)
        tag("bpmndi:BPMNShape", id: "#{node.id}_di", bpmnElement: node.id,
                                isMarkerVisible: (true if node.type == :exclusive_gateway),
                                isExpanded: (true if node.sub_process?)) do
          bounds(node.shape.x, node.shape.y, node.shape.w, node.shape.h)
          tag("bpmndi:BPMNLabel") { bounds(*node.shape.label) } if node.shape.label
        end
      end

      def edge(flow)
        tag("bpmndi:BPMNEdge", id: "#{flow.id}_di", bpmnElement: flow.id) do
          flow.waypoints.each { |x, y| tag("di:waypoint", x: x.round, y: y.round) }
          tag("bpmndi:BPMNLabel") { bounds(*flow.label_at) } if flow.label_at
        end
      end

      def bounds(x, y, w, h) = tag("dc:Bounds", x: x.round, y: y.round, width: w.round, height: h.round)

      # ---- A very small XML writer ------------------------------------------

      # Emits one element. Nil attributes are left out, and an element whose
      # block produces nothing collapses to a self-closing tag or, for wrappers
      # like extensionElements, disappears along with its attributes' absence.
      def tag(name, text = nil, **attrs)
        attributes = attrs.compact.map { |k, v| %( #{k}="#{escape(v, attribute: true)}") }.join
        open = "#{'  ' * @depth}<#{name}#{attributes}"
        return @lines << "#{open}>#{escape(text)}</#{name}>" if text

        mark = @lines.size
        @lines << "#{open}>"
        @depth += 1
        yield if block_given?
        @depth -= 1
        if @lines.size > mark + 1
          @lines << "#{'  ' * @depth}</#{name}>"
        elsif attributes.empty? && WRAPPERS.include?(name)
          @lines.pop
        else
          @lines[mark] = "#{open} />"
        end
      end

      WRAPPERS = %w[bpmn:extensionElements zeebe:taskHeaders zeebe:ioMapping zeebe:assignmentDefinition].freeze

      def escape(value, attribute: false)
        text = value.to_s.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;")
        attribute ? text.gsub('"', "&quot;").gsub("\n", "&#10;") : text
      end

      def camelize(type) = type.to_s.gsub(/_([a-z])/) { Regexp.last_match(1).upcase }
      def boundary?(node) = node.type == :boundary_event
      def start?(node) = node.type == :start_event
    end
  end
end
