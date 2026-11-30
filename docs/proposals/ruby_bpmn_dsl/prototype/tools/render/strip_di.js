#!/usr/bin/env node
// Remove bpmndi:BPMNDiagram elements, leaving the rest of the text untouched.
// Usage: strip_di.js <input.bpmn> <output.bpmn>
import fs from 'node:fs';

const [input, output] = process.argv.slice(2);
if (!input || !output) {
  console.error('usage: strip_di.js <input.bpmn> <output.bpmn>');
  process.exit(2);
}
const xml = fs.readFileSync(input, 'utf8');
// Prefix may vary (bpmndi:, di:, none with default ns); match any prefix bound to BPMNDiagram.
const re = /[ \t]*<(?:([\w.-]+):)?BPMNDiagram\b[^>]*?(?:\/>|>[\s\S]*?<\/(?:\1:)?BPMNDiagram\s*>)[ \t]*\r?\n?/g;
let n = 0;
const out = xml.replace(re, () => { n++; return ''; });
if (n === 0) console.error('note: no BPMNDiagram element found; copying unchanged');
else console.error(`removed ${n} BPMNDiagram element(s)`);
fs.writeFileSync(output, out);
