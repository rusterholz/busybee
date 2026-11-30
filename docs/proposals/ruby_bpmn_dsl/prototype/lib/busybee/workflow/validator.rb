# frozen_string_literal: true

module Busybee
  class Workflow
    # Checks the compiled graph before any XML exists, so a mistake is reported
    # in the workflow's own terms (step ids, DSL words) at build time instead of
    # as an engine rejection at deploy time. Every problem is collected, then
    # raised together.
    class Validator
      def initialize(process)
        @process = process
        @problems = []
      end

      def validate!
        @process.root.each_scope { |scope| check_scope(scope) }
        @process.nodes_by_id.each_value { |node| check_worker_contract(node) if node.props[:worker] }
        return if @problems.empty?

        raise InvalidWorkflow, "#{@process.id} is not a valid workflow:\n#{@problems.map { |p| "  - #{p}" }.join("\n")}"
      end

      private

      def check_scope(scope)
        local = scope.nodes.to_h { |n| [n.id, n] }
        scope.flows.each { |flow| check_target(flow, local) }
        scope.nodes.each do |node|
          check_reachable(node, scope)
          check_conditions(node, scope) if %i[exclusive_gateway inclusive_gateway].include?(node.type)
        end
      end

      def check_target(flow, local)
        return if local.key?(flow.target)

        @problems << if @process.nodes_by_id.key?(flow.target)
                       "go_to :#{flow.target} from :#{flow.source} crosses a subprocess boundary, which BPMN " \
                         "sequence flows can't do; end the scope and decide after it, or throw an error out of it"
                     else
                       "go_to :#{flow.target} from :#{flow.source} points at a step that doesn't exist"
                     end
      end

      def check_reachable(node, scope)
        return if node.type == :start_event || node.type == :boundary_event || node.props[:triggered_by]
        return if node.props[:compensation]
        return if scope.flows.any? { |f| f.target == node.id }

        @problems << "step :#{node.id} can never be reached: nothing flows into it"
      end

      def check_conditions(node, scope)
        outgoing = scope.flows.select { |f| f.source == node.id }
        return if outgoing.size < 2

        outgoing.each do |flow|
          next if flow.condition || flow.id == node.props[:default_flow]

          @problems << "gateway :#{node.id} has a branch to :#{flow.target} with no `if:` condition"
        end
      end

      # The payoff of declaring the workflow next to the workers: the task's
      # wiring is checked against what the worker class says it reads and returns.
      def check_worker_contract(node)
        config = node.props[:worker].configuration
        declared = config.inputs.to_h { |i| [i.name.to_s, i] }
        mapped = node.props[:inputs].map { |target, _| target.split(".").first }

        (node.props[:headers].keys.map(&:to_s) + mapped - declared.keys).each do |name|
          @problems << "task :#{node.id} passes `#{name}`, which #{node.props[:worker]} doesn't declare"
        end
        declared.each_value do |input|
          next unless input.required && Array(input.source) == [:header]
          next if node.props[:headers].key?(input.name) || node.props[:headers].key?(input.name.to_s)

          @problems << "task :#{node.id} must set header `#{input.name}`, which #{node.props[:worker]} requires"
        end
        outputs = config.outputs.map { |o| o.name.to_s }
        node.props[:outputs].each do |_, source|
          root = source.delete_prefix("=").strip[/\A[A-Za-z_]\w*/]
          next if root.nil? || outputs.empty? || outputs.include?(root)

          @problems << "task :#{node.id} maps output `#{root}`, which #{node.props[:worker]} doesn't return"
        end
      end
    end
  end
end
