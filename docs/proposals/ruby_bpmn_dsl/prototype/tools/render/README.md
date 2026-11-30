# BPMN render / layout / lint tools

Small Node (ESM) toolkit for looking at BPMN 2.0 files and comparing layouts.

    npm ci        # installs bpmn-js, bpmn-auto-layout (2.0.0-alpha.2), bpmn-moddle, zeebe-bpmn-moddle, bpmnlint

Playwright/Chromium are expected to be installed globally (`require('playwright')` must resolve);
they are intentionally not in package.json.

## Commands

- `node render.js in.bpmn out.png [--scale=2] [--padding=20] [--plane=<subprocessId>]`
  Renders with the bpmn-js Viewer (loaded from `node_modules`, no CDN) in headless Chromium.
  Viewport is sized from the canvas `inner` bounds + padding, so large diagrams are not cropped.
  Import warnings go to stderr; a failed import exits 1. Viewer UI overlays (drill-down buttons,
  breadcrumbs) are hidden; the bpmn.io watermark is hidden only if it overlaps the diagram.
  Files with collapsed subprocesses have one plane per subprocess (bpmn-auto-layout 2.x emits
  these); the root plane is rendered by default, use `--plane=<subprocessId>` for the contents.
- `node autolayout.js in.bpmn out.bpmn` - bpmn-auto-layout `layoutProcess`; existing DI is discarded.
  Prints the library version and any warnings to stderr.
- `node strip_di.js in.bpmn out.bpmn` - removes `bpmndi:BPMNDiagram` elements textually
  (rest of the file is untouched, including `zeebe:` extensions).
- `node lint.js in.bpmn` - parses with bpmn-moddle + Zeebe extension, prints parse warnings, then
  `bpmnlint:recommended` findings. Exit 1 only on parse failure or unresolved references.
