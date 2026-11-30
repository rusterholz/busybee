#!/usr/bin/env node
// Render a BPMN 2.0 file to PNG using bpmn-js (Viewer) in headless Chromium.
// Usage: render.js <input.bpmn> <output.png> [--scale=2] [--padding=20]
import fs from 'node:fs';
import path from 'node:path';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';

const require = createRequire(import.meta.url);
const here = path.dirname(fileURLToPath(import.meta.url));

const args = process.argv.slice(2);
const opts = { scale: 2, padding: 20 };
const pos = [];
for (const a of args) {
  const m = /^--(scale|padding)=(.+)$/.exec(a);
  const pm = /^--plane=(.+)$/.exec(a);
  if (m) opts[m[1]] = Number(m[2]); else if (pm) opts.plane = pm[1]; else pos.push(a);
}
if (pos.length !== 2 || !(opts.scale > 0) || !(opts.padding >= 0)) {
  console.error('usage: render.js <input.bpmn> <output.png> [--scale=2] [--padding=20] [--plane=<subprocessId>]');
  process.exit(2);
}
const [input, output] = pos;
const xml = fs.readFileSync(input, 'utf8');

const viewerJs = fs.readFileSync(
  path.join(here, 'node_modules/bpmn-js/dist/bpmn-viewer.production.min.js'), 'utf8');
const diagramCss = fs.readFileSync(
  path.join(here, 'node_modules/bpmn-js/dist/assets/diagram-js.css'), 'utf8');
// bpmn-js-bpmn.css embeds the icon font as data URIs? use the file next to it if present
const bpmnCssPath = path.join(here, 'node_modules/bpmn-js/dist/assets/bpmn-js.css');
const bpmnCss = fs.existsSync(bpmnCssPath) ? fs.readFileSync(bpmnCssPath, 'utf8') : '';

const { chromium } = require('playwright');

const html = `<!DOCTYPE html><html><head><meta charset="utf-8"><style>
${diagramCss}
${bpmnCss}
/* drill-down buttons are viewer UI overlays outside the diagram bounds */
.bjs-drilldown,.bjs-breadcrumbs{display:none !important;}
html,body{margin:0;padding:0;background:#fff;}
#canvas{position:absolute;left:0;top:0;width:800px;height:600px;background:#fff;}
</style></head><body><div id="canvas"></div></body></html>`;

const browser = await chromium.launch();
let code = 0;
try {
  const page = await browser.newPage({ viewport: { width: 800, height: 600 }, deviceScaleFactor: opts.scale });
  page.on('pageerror', e => console.error('page error:', e.message));
  await page.setContent(html);
  await page.addScriptTag({ content: viewerJs });

  const res = await page.evaluate(async ({ xml, plane }) => {
    const viewer = new BpmnJS({ container: '#canvas' });
    window.__viewer = viewer;
    try {
      const { warnings } = await viewer.importXML(xml);
      const canvas = viewer.get('canvas');
      const planes = canvas.getRootElements().map(r => r.id);
      if (plane) {
        const root = canvas.getRootElements().find(r => r.id === plane || r.id === plane + '_plane'
          || (r.businessObject && r.businessObject.id === plane));
        if (!root) return { ok: false, error: 'no plane for "' + plane + '"; available: ' + planes.join(', '), warnings: [] };
        canvas.setRootElement(root);
      }
      const inner = canvas.viewbox().inner;
      return { ok: true, planes, warnings: warnings.map(w => w.message || String(w)), inner };
    } catch (err) {
      return { ok: false, error: err.message, warnings: (err.warnings || []).map(w => w.message || String(w)) };
    }
  }, { xml, plane: opts.plane });

  for (const w of res.warnings) console.error('bpmn-js warning: ' + w);
  if (res.ok && res.planes.length > 1 && !opts.plane)
    console.error('note: file has ' + res.planes.length + ' planes (collapsed subprocesses): ' + res.planes.join(', ') + '; use --plane=<id> to render one');
  if (!res.ok) {
    console.error('bpmn-js import failed: ' + res.error);
    code = 1;
  } else {
    const { inner } = res;
    const pad = opts.padding;
    const W = Math.max(1, Math.ceil(inner.width + 2 * pad));
    const H = Math.max(1, Math.ceil(inner.height + 2 * pad));
    await page.setViewportSize({ width: W, height: H });
    // Resize container, then set viewbox so that diagram bounds + padding fill it 1:1.
    const hideLogo = await page.evaluate(({ inner, pad, W, H }) => {
      const c = document.getElementById('canvas');
      c.style.width = W + 'px'; c.style.height = H + 'px';
      const canvas = window.__viewer.get('canvas');
      canvas.resized();
      canvas.viewbox({ x: inner.x - pad, y: inner.y - pad, width: W, height: H });
      // bpmn.io watermark: hide only if it overlaps the diagram (it sits bottom-right)
      const logo = document.querySelector('.bjs-powered-by');
      if (!logo) return false;
      const lr = logo.getBoundingClientRect();
      const g = document.querySelector('.djs-container svg .viewport');
      const dr = g.getBoundingClientRect();
      const overlap = lr.left < dr.right && lr.right > dr.left && lr.top < dr.bottom && lr.bottom > dr.top;
      if (overlap) logo.style.display = 'none';
      return overlap;
    }, { inner, pad, W, H });
    if (hideLogo) console.error('note: bpmn.io watermark overlapped diagram, hidden');
    await page.screenshot({ path: output, clip: { x: 0, y: 0, width: W, height: H } });
    console.error(`rendered ${output}: ${W}x${H} css px, scale ${opts.scale} -> ${Math.round(W * opts.scale)}x${Math.round(H * opts.scale)} px`);
  }
} catch (e) {
  console.error('render failed: ' + (e.stack || e));
  code = 1;
} finally {
  await browser.close();
}
process.exit(code);
