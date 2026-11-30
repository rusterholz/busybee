#!/usr/bin/env node
// Auto-layout a BPMN file with bpmn-auto-layout (discards any existing DI).
// Usage: autolayout.js <input.bpmn> <output.bpmn>
import fs from 'node:fs';
import { layoutProcess } from 'bpmn-auto-layout';

const [input, output] = process.argv.slice(2);
if (!input || !output) {
  console.error('usage: autolayout.js <input.bpmn> <output.bpmn>');
  process.exit(2);
}
console.error('bpmn-auto-layout ' + JSON.parse(fs.readFileSync(new URL('./node_modules/bpmn-auto-layout/package.json', import.meta.url), 'utf8')).version);
try {
  const result = await layoutProcess(fs.readFileSync(input, 'utf8'));
  // 1.x returns a string; 2.x alpha may return { xml, warnings } -- handle both
  const xml = typeof result === 'string' ? result : result.xml;
  const warnings = typeof result === 'string' ? [] : (result.warnings || []);
  for (const w of warnings) console.error('layout warning: ' + (w.message || JSON.stringify(w)));
  fs.writeFileSync(output, xml);
} catch (e) {
  console.error('autolayout failed: ' + (e.stack || e));
  process.exit(1);
}
