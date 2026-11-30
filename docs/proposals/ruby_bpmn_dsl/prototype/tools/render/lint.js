#!/usr/bin/env node
// Parse with bpmn-moddle + zeebe extension, then run bpmnlint:recommended.
// Exit non-zero only on parse failure or unresolved references.
// Usage: lint.js <input.bpmn>
import fs from 'node:fs';
import { createRequire } from 'node:module';
import { BpmnModdle } from 'bpmn-moddle';
import Linter from 'bpmnlint/lib/linter.js';
import NodeResolver from 'bpmnlint/lib/resolver/node-resolver.js';

const require = createRequire(import.meta.url);
const zeebe = require('zeebe-bpmn-moddle/resources/zeebe.json');

const [input] = process.argv.slice(2);
if (!input) { console.error('usage: lint.js <input.bpmn>'); process.exit(2); }

const moddle = new BpmnModdle({ zeebe });
let definitions, warnings;
try {
  ({ rootElement: definitions, warnings } = await moddle.fromXML(fs.readFileSync(input, 'utf8')));
} catch (e) {
  console.error('PARSE FAILURE: ' + e.message);
  process.exit(1);
}

let code = 0;
console.log(`== parse warnings (${warnings.length}) ==`);
for (const w of warnings) {
  const unresolved = /unresolved reference/i.test(w.message);
  if (unresolved) code = 1;
  console.log((unresolved ? 'ERROR ' : 'warn  ') + w.message.replace(/\s+/g, ' '));
}

const linter = new Linter({ config: { extends: 'bpmnlint:recommended' }, resolver: new NodeResolver() });
const reports = await linter.lint(definitions);
let count = 0;
console.log('== bpmnlint:recommended ==');
for (const [rule, list] of Object.entries(reports)) {
  for (const r of list) {
    count++;
    console.log(`${(r.category || '').padEnd(5)} ${rule}  ${r.id}: ${r.message}`);
  }
}
console.log(count === 0 ? 'no lint findings' : `${count} lint finding(s)`);
process.exit(code);
