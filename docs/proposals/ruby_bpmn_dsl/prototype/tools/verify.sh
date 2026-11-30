#!/usr/bin/env bash
# Runs every check the report cites, from the repository root:
#   docs/proposals/ruby_bpmn_dsl/prototype/tools/verify.sh
#
# Needs: bundle install, and Java for the local Zeebe engine (no Docker).
set -euo pipefail

proto="$(cd "$(dirname "$0")/.." && pwd)"
root="$(cd "$proto/../../../.." && pwd)"
demo="$root/spec/demo/app/bpmn"
cd "$root"

echo "== 1. Compile every example workflow to BPMN"
ruby "$proto/examples/build.rb"

echo "== 2. Generated demo workflows are semantically identical to the hand-drawn ones"
for name in ship_order prepare_order deliver_shipment; do
  ruby "$proto/tools/bpmn_equiv.rb" "$demo/$name.bpmn" "$proto/out/$name.bpmn" | sed "s|$root/||g"
done

echo "== 3. Build-time validation messages"
bundle exec ruby "$proto/examples/mistakes.rb" | grep -c "not a valid workflow\|used twice\|can't go directly" |
  sed 's/$/ mistakes reported/'

echo "== 4. A real Zeebe engine accepts every generated file"
"$proto/tools/zeebe/start.sh" | tail -1
bundle exec ruby "$proto/tools/deploy.rb" "$proto"/out/*.bpmn

echo "== 5. The demo app's own BPMN specs, unmodified, against the hand-drawn files"
BPMN_DIR="$demo" bundle exec rspec --options /dev/null -r "$proto/tools/demo_specs/spec_helper.rb" \
  spec/demo/spec/bpmn --format progress | tail -2

echo "== 6. The same specs against the generated files"
BPMN_DIR="$proto/out" bundle exec rspec --options /dev/null -r "$proto/tools/demo_specs/spec_helper.rb" \
  spec/demo/spec/bpmn --format progress | tail -2

echo "== 7. Workflows that exist only as Ruby, executed on the engine"
bundle exec rspec --options /dev/null "$proto/spec" --format documentation
