# frozen_string_literal: true

module Busybee
  class Workflow
    # Zeebe marks an expression with a leading "=". In the DSL a String in an
    # expression position is always FEEL, so the marker is optional there and
    # added here; other Ruby values become the FEEL literal for that value.
    module Feel
      module_function

      def expr(value)
        case value
        when String then value.lstrip.start_with?("=") ? value : "= #{value}"
        when Symbol then "= #{value}"
        else "= #{literal(value)}"
        end
      end

      def literal(value)
        case value
        when nil then "null"
        when String then value.inspect
        when Array then "[#{value.map { |v| literal(v) }.join(', ')}]"
        when Hash then "{#{value.map { |k, v| "#{k}: #{literal(v)}" }.join(', ')}}"
        else value.to_s
        end
      end
    end
  end
end
