# Prototype: BPMN workflows declared in Ruby

A working sketch of the design in [`../REPORT.md`](../REPORT.md). It is not part of the gem, is not loaded by it, and is not held to its lint rules. It needs only Ruby to compile workflows; the engine checks need the gem's bundle and Java.

## Run it

From the repository root:

```sh
ruby docs/proposals/ruby_bpmn_dsl/prototype/examples/build.rb     # compile every example to out/*.bpmn
docs/proposals/ruby_bpmn_dsl/prototype/tools/verify.sh            # every check the report cites
```

`verify.sh` starts a real Zeebe 8.10.9 broker as a plain Java process (no Docker; see [`tools/zeebe/README.md`](tools/zeebe/README.md)), which downloads about 400 MB on first use.

## What's where

| Path | What it is |
|------|------------|
| `lib/busybee/workflow.rb` | `Busybee::Workflow`, the base class: `flow do ... end`, `to_bpmn` |
| `lib/busybee/workflow/dsl.rb` | Layer 1: one method per BPMN construct; records the block tree |
| `lib/busybee/workflow/sugar.rb` | Layer 2: `guard`, `approval`, `retrying`, `saga`, `run`, as plain methods over Layer 1 |
| `lib/busybee/workflow/tree.rb` | The block tree the DSL records |
| `lib/busybee/workflow/compiler.rb` | Block tree to graph, by tracking dangling flows |
| `lib/busybee/workflow/model.rb` | The graph: nodes, flows, scopes |
| `lib/busybee/workflow/validator.rb` | Build-time checks, including against `Busybee::Worker` declarations |
| `lib/busybee/workflow/layout.rb` | Diagram coordinates, by recursion over the block tree |
| `lib/busybee/workflow/xml.rb` | BPMN 2.0 XML with Zeebe extensions and the diagram section |
| `examples/demo/` | The demo app's three hand-drawn processes, declared in Ruby |
| `examples/showcase/` | Workflows that exercise the rest of the vocabulary |
| `examples/mistakes.rb` | What each build-time error looks like |
| `out/` | The compiled examples; open them in Camunda Modeler |
| `spec/engine_spec.rb` | Process instances driven through Ruby-only workflows on a real engine |
| `tools/bpmn_equiv.rb` | Semantic comparison of two BPMN files |
| `tools/demo_specs/` | Runs the demo app's BPMN specs against any directory of BPMN files |
| `tools/render/` | Node scripts: render BPMN to PNG with bpmn-js, run `bpmn-auto-layout`, lint |
| `tools/zeebe/` | Start and stop a local Zeebe broker without Docker |
