# frozen_string_literal: true

# Prototype of a Ruby DSL for declaring BPMN workflows. Not part of the gem;
# see ../../REPORT.md for the design this illustrates.
module Busybee
  # Base class for a workflow declared in Ruby:
  #
  #   class ShipOrder < Busybee::Workflow
  #     flow do
  #       task :load_order_shipments
  #       finish
  #     end
  #   end
  #
  #   ShipOrder.to_bpmn   # => the BPMN XML, diagram included
  class Workflow
    class InvalidWorkflow < StandardError; end
    class DuplicateId < InvalidWorkflow; end
    class Misplaced < InvalidWorkflow; end

    require_relative "workflow/feel"
    require_relative "workflow/model"
    require_relative "workflow/tree"
    require_relative "workflow/dsl"
    require_relative "workflow/sugar"
    require_relative "workflow/validator"
    require_relative "workflow/compiler"
    require_relative "workflow/layout"
    require_relative "workflow/xml"

    include DSL
    include Sugar

    class << self
      def process_id(value = nil)
        @process_id = value.to_s if value
        @process_id ||= name.split("::").last.gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase
      end

      def process_name(value = nil)
        @process_name = value if value
        @process_name ||= process_id.tr("_-", "  ").gsub(/\b[a-z]/, &:upcase)
      end

      # Declares the steps. The block is kept, not run: nothing is built until
      # the workflow is compiled, so workflows and workers can refer to each
      # other freely and a worker process pays nothing for them at boot.
      def flow(&block)
        @flow = block
      end

      # Compile once: block tree, then graph, then diagram coordinates.
      def build
        @build ||= begin
          tree = new.record(&@flow)
          process = Compiler.new(tree, process_id: process_id, name: process_name).compile
          Layout.new(process, tree).run
          [process, tree]
        end
      end

      def process = build.first

      # The worker classes generated for this workflow's inline `run` steps.
      def workers = build && inline_workers
      def inline_workers = (@inline_workers ||= [])
      def to_bpmn = Xml.new(process).render
    end

    def record(&block)
      root = Tree::Sequence.new
      within(:flow, root, &block)
      root
    end
  end
end
