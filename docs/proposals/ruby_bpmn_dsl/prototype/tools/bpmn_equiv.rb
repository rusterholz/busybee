#!/usr/bin/env ruby
# frozen_string_literal: true

# Compares two BPMN files for semantic equality, ignoring everything a
# generator is free to choose: sequence flow ids, element order, the diagram
# section, the ids of the unnamed start/end events inside subprocesses, and
# the ids of <bpmn:message>-style definitions. Everything the engine acts on
# is compared: each element's type, name, parent scope, Zeebe extensions,
# event definition, multi-instance settings, and every flow's endpoints,
# condition, label and default-ness.
#
#   ruby tools/bpmn_equiv.rb hand_drawn.bpmn generated.bpmn

require "rexml/document"

BPMN = "http://www.omg.org/spec/BPMN/20100524/MODEL"
SKIP = %w[incoming outgoing extensionElements sequenceFlow multiInstanceLoopCharacteristics].freeze

def canonical(path)
  doc = REXML::Document.new(File.read(path))
  defs = {}
  doc.root.elements.each { |e| defs[e.attributes["id"]] = e unless %w[process BPMNDiagram].include?(e.name) }
  process = doc.root.elements.to_a.find { |e| e.name == "process" }
  facts = [[:process, process.attributes["id"], process.attributes["name"]]]
  walk(process, process.attributes["id"], defs, {}, facts)
  facts.map(&:inspect).sort
end

# Unnamed none-start and none-end events directly inside a subprocess carry no
# meaning in their id, so they are renamed after their parent.
def rename_implicit(scope, parent_id, renames)
  scope.elements.each do |e|
    next unless %w[startEvent endEvent].include?(e.name) && e.attributes["name"].nil?
    next if e.elements.to_a.any? { |c| c.name.end_with?("EventDefinition") }

    renames[e.attributes["id"]] = "#{parent_id}/#{e.name}"
  end
end

def walk(scope, scope_id, defs, renames, facts)
  rename_implicit(scope, scope_id, renames) if scope.name == "subProcess"
  id = ->(raw) { renames.fetch(raw, raw) }
  flows = scope.elements.to_a.select { |e| e.name == "sequenceFlow" }
  flow_target = flows.to_h { |f| [f.attributes["id"], id.(f.attributes["targetRef"])] }

  scope.elements.each do |e|
    next if SKIP.include?(e.name) || e.namespace != BPMN || e.name.end_with?("EventDefinition")

    facts << [:node, id.(e.attributes["id"]), e.name, e.attributes["name"], scope_id,
              e.attributes["attachedToRef"], e.attributes["cancelActivity"], e.attributes["triggeredByEvent"],
              (flow_target[e.attributes["default"]] if e.attributes["default"]),
              extensions(e), event(e, defs), multi_instance(e)]
    walk(e, e.attributes["id"], defs, renames, facts) if e.name == "subProcess"
  end
  flows.each do |f|
    condition = f.elements.to_a.find { |c| c.name == "conditionExpression" }&.text&.strip
    facts << [:flow, id.(f.attributes["sourceRef"]), id.(f.attributes["targetRef"]), f.attributes["name"], condition]
  end
end

def extensions(element)
  ext = element.elements.to_a.find { |c| c.name == "extensionElements" } or return []
  ext.elements.to_a.flat_map { |c| flatten(c) }.sort
end

def flatten(element)
  own = element.attributes.empty? ? [] : ["#{element.name} #{element.attributes.to_a.map { |a| "#{a.name}=#{a.value}" }.sort.join(' ')}"]
  own + element.elements.to_a.flat_map { |c| flatten(c) }
end

def event(element, defs)
  definition = element.elements.to_a.find { |c| c.name.end_with?("EventDefinition") } or return nil
  ref = definition.attributes.to_a.find { |a| a.name.end_with?("Ref") }&.value
  target = defs[ref]
  [definition.name, target&.attributes&.[]("name"), target && extensions(target),
   definition.elements.to_a.map { |c| [c.name, c.text] }]
end

def multi_instance(element)
  mi = element.elements.to_a.find { |c| c.name == "multiInstanceLoopCharacteristics" } or return nil
  [mi.attributes["isSequential"], extensions(mi)]
end

if $PROGRAM_NAME == __FILE__
  a, b = ARGV.map { |path| canonical(path) }
  if a == b
    puts "EQUIVALENT  #{ARGV[0]}  ==  #{ARGV[1]}  (#{a.size} facts)"
  else
    puts "DIFFERENT  #{ARGV[0]}  vs  #{ARGV[1]}"
    (a - b).each { |fact| puts "  only in first:  #{fact}" }
    (b - a).each { |fact| puts "  only in second: #{fact}" }
    exit 1
  end
end
