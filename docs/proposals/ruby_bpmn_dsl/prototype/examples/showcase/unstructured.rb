# frozen_string_literal: true

# The escape hatch on its own. This is the textbook process that no nesting of
# blocks can express (Kiepuszewski et al., 2000): two parallel paths, where a
# step on one must also wait for a step on the other. C needs A and B; D needs
# only B. Written with bare gateways and go_to, it is exactly as awkward as it
# is unusual.
class Unstructured < Busybee::Workflow
  flow do
    parallel :begin do
      branch do
        task :a
        go_to :a_and_b
      end
      branch do
        task :b
        parallel :after_b do
          branch { go_to :a_and_b }
          branch do
            task :d
            go_to :finally
          end
        end
      end
    end

    gateway :a_and_b, :parallel
    task :c
    gateway :finally, :parallel
    finish
  end
end
