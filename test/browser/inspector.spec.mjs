// Headless Chromium (WebGL via SwiftShader) end-to-end checks for SciMLInspector.
//
//   node inspector.spec.mjs <base-url> [results.json]
//
// Environment: CHROME_PATH (default /usr/bin/google-chrome).
// Prints one JSON line per check and exits non-zero when any check fails. The Julia
// side (test/browser_tests.jl) starts the fixture server and turns the results into
// @test calls.

import { chromium } from 'playwright-core';
import { writeFileSync } from 'node:fs';

const base = process.argv[2] || 'http://127.0.0.1:9471';
const outFile = process.argv[3];
const chromePath = process.env.CHROME_PATH || '/usr/bin/google-chrome';
// run some sections only, for example SCIML_INSPECTOR_BROWSER_ONLY=live,fork (default: all)
const only = (process.env.SCIML_INSPECTOR_BROWSER_ONLY || '').split(',').filter(Boolean);
const wanted = section => only.length === 0 || only.includes(section);
const results = [];

function record(name, ok, detail = '') {
  const r = { name, ok: !!ok, detail: String(detail).slice(0, 600) };
  results.push(r);
  console.log(JSON.stringify(r));
}

async function check(name, fn) {
  try {
    const out = await fn();
    if (out === false) record(name, false, 'returned false');
    else record(name, true, typeof out === 'string' ? out : '');
  } catch (e) {
    record(name, false, (e && e.stack ? e.stack.split('\n').slice(0, 3).join(' | ') : e) + await openPages(name));
  }
}

// What the pages still open look like after a failure. With SCIML_INSPECTOR_BROWSER_SHOTS=<dir> also as images.
async function openPages(name) {
  const dir = process.env.SCIML_INSPECTOR_BROWSER_SHOTS, out = [];
  for (const [i, p] of browser.contexts().flatMap(c => c.pages()).entries()) {
    out.push(`${p.url()}${(p.__problems || []).length ? `: ${p.__problems.join('; ')}` : ''}`);
    if (dir) await p.screenshot({ path: `${dir}/${name.replace(/[^a-z0-9]+/gi, '-').slice(0, 40)}-${i}.png` }).catch(() => {});
  }
  return out.length ? ` | open pages: ${out.join(', ')}` : '';
}

function assert(cond, msg) { if (!cond) throw new Error(msg); }

const browser = await chromium.launch({
  executablePath: chromePath,
  headless: true,
  args: ['--use-angle=swiftshader', '--enable-unsafe-swiftshader', '--ignore-gpu-blocklist', '--no-sandbox'],
});

// Every page is watched for console errors/warnings, uncaught exceptions, failed
// requests and HTTP >= 400 responses.
async function openPage(ctx, route, { width = 1280, height = 900, view = true, unfold = true } = {}) {
  const page = await ctx.newPage();
  await page.setViewportSize({ width, height });
  page.__problems = [];
  page.on('console', m => { if (m.type() === 'error') page.__problems.push(`console.error: ${m.text()}`); });
  page.on('pageerror', e => page.__problems.push(`pageerror: ${e.message}`));
  page.on('requestfailed', q => {
    const why = q.failure()?.errorText || '';
    // navigating away aborts the websocket / pending fetches; that is not an app error
    if (!/ERR_ABORTED/.test(why)) page.__problems.push(`requestfailed: ${q.url()} ${why}`);
  });
  page.on('response', r => { if (r.status() >= 400) page.__problems.push(`http ${r.status()}: ${r.url()}`); });
  await page.goto(base + route, { waitUntil: 'load' });
  if (view) await waitReady(page, unfold);
  return page;
}

async function waitReady(page, unfold = true) {
  await page.waitForSelector('.si-root [data-si-role="canvas"] canvas', { timeout: 60000 });
  // the WGLMakie canvas has a non-zero drawing buffer once the scene is mounted
  await page.waitForFunction(() => {
    const c = document.querySelector('.si-root [data-si-role="canvas"] canvas');
    return c && c.width > 0 && c.height > 0;
  }, null, { timeout: 60000 });
  await page.waitForTimeout(300);
  if (unfold) await page.$$eval('details.si-section', els => els.forEach(e => { e.open = true; }));
}

const sel = role => `[data-si-role="${role}"]`;
const rootAttr = (page, name) => page.$eval('.si-root', (el, n) => el.getAttribute(n), name);
const attrOf = (page, role, name) => page.$eval(sel(role), (el, n) => el.getAttribute(n), name);
const encodingOf = (page, k = 1) => attrOf(page, `plot-${k}`, 'data-encoding');
const plotKinds = page => page.$$eval('[data-si-role="plots"] > [data-kind]', els => els.map(e => e.dataset.kind).join());
const text = (page, role) => page.$eval(sel(role), el => el.innerText.trim());

async function waitText(page, role, pred, timeout = 15000) {
  const t0 = Date.now();
  let last = '';
  while (Date.now() - t0 < timeout) {
    last = await text(page, role).catch(() => '');
    if (pred(last)) return last;
    await page.waitForTimeout(100);
  }
  throw new Error(`timeout waiting on ${role}; last text: ${JSON.stringify(last)}`);
}

async function waitValue(page, role, pred, timeout = 10000) {
  const t0 = Date.now();
  let last = null;
  while (Date.now() - t0 < timeout) {
    last = await page.$eval(sel(role), el => el.value).catch(() => null);
    if (pred(last)) return last;
    await page.waitForTimeout(100);
  }
  throw new Error(`timeout waiting on ${role} value; last value: ${JSON.stringify(last)}`);
}

async function waitAttr(page, selector, attr, pred, timeout = 15000) {
  const t0 = Date.now();
  let last = null;
  while (Date.now() - t0 < timeout) {
    last = await page.$eval(selector, (el, a) => el.getAttribute(a), attr).catch(() => null);
    if (last !== null && pred(last)) return last;
    await page.waitForTimeout(100);
  }
  throw new Error(`timeout waiting on ${selector}[${attr}]; last: ${JSON.stringify(last)}`);
}

// the settings section shows the selected plot
async function openSettings(page, k) {
  await page.click(`${sel(`plot-head-${k}`)} b`);
  await waitAttr(page, sel(`plot-settings-${k}`), 'data-selected', v => v === '1');
}

// The first plot of a kind compiles for seconds, so wait for the kinds rather than for a fixed time.
async function waitKinds(page, kinds, timeout = 90000) {
  await page.waitForFunction(want => {
    const now = [...document.querySelectorAll('[data-si-role="plots"] > [data-kind]')].map(e => e.dataset.kind).join();
    return now === want && document.querySelector('[data-si-role="plot-busy"]').innerText.trim() === '';
  }, kinds, { timeout }).catch(async () => {
    throw new Error(`timeout waiting for plots ${kinds}; now ${await plotKinds(page)}: ${await text(page, 'plot-message')}`);
  });
}

// Every header lies over the top of its plot: the page's grid and the figure agree.
async function plotBoxes(page) {
  return page.$$eval('[data-si-role="plots"] > [data-kind]', els => {
    const c = document.querySelector('.si-root [data-si-role="canvas"] canvas').getBoundingClientRect();
    return els.map(e => { const r = e.getBoundingClientRect(); return { x: r.x - c.x, y: r.y - c.y, w: r.width, h: r.height, W: c.width, H: c.height }; });
  });
}
// Saturated pixels inside each plot, header excluded. The page may still be laid out, so every try measures anew.
async function waitPlotsDrawn(page, min = 25) {
  const region = async k => {
    const b = (await plotBoxes(page))[k];
    return b && [b.x / b.W, (b.y + 34) / b.H, (b.x + b.w) / b.W, (b.y + b.h) / b.H];
  };
  const out = [];
  for (let k = 0; k < (await plotBoxes(page)).length; k++) out.push(await waitChromatic(page, () => region(k), min));
  return out.join(', ');
}

async function selectIndex(page, role, idx) {
  await page.selectOption(sel(role), { index: idx });
}

async function optionLabels(page, role) {
  return page.$$eval(`${sel(role)} option`, os => os.map(o => o.textContent.trim()));
}

async function fill(page, role, value) {
  // Bonito TextField / NumberInput sync on `change`
  await page.fill(sel(role), String(value));
  await page.$eval(sel(role), el => el.dispatchEvent(new Event('change', { bubbles: true })));
}

async function setRange(page, role, idx) {
  await page.$eval(sel(role), (el, i) => {
    el.value = String(i);
    el.dispatchEvent(new Event('input', { bubbles: true }));
  }, idx);
}

// Let a dragged slider go: browsers send one `change` event then.
async function letGo(page, role) {
  await page.$eval(sel(role), el => el.dispatchEvent(new Event('change', { bubbles: true })));
}

// Controls of plot headers that stick out of their header or lie on top of the plot below it.
const headerTrouble = page => page.$$eval('.si-plot-head', heads => heads.flatMap(h => {
  const r = h.getBoundingClientRect();
  return [...h.children].filter(e => e.getClientRects().length).flatMap(e => {
    const b = e.getBoundingClientRect(), who = e.dataset.siRole || e.className || e.tagName;
    const out = b.right > r.right + 1 || b.bottom > r.bottom + 1 ? [`${who} outside its header`] : [];
    return e.matches('.si-chip') && e.scrollWidth > e.clientWidth + 1 ? [...out, `${who} is cut off`] : out;
  });
}));
async function assertHeadersFit(page) {
  let bad = await headerTrouble(page);
  for (let k = 0; k < 25 && bad.length; k++) { await page.waitForTimeout(200); bad = await headerTrouble(page); }
  assert(bad.length === 0, bad.join(', '));
}
// The role of the control with the keyboard, once it is what is wanted.
async function waitFocus(page, ok, timeout = 5000) {
  const t0 = Date.now(), now = () => page.evaluate(() => document.activeElement?.dataset?.siRole || document.activeElement?.tagName || '');
  let role = await now();
  while (!ok(role) && Date.now() - t0 < timeout) { await page.waitForTimeout(50); role = await now(); }
  assert(ok(role), `the focus is on ${role}, not ${ok}`);
  return role;
}
const press = async (page, role, key = 'Enter') => { await page.focus(sel(role)); await page.keyboard.press(key); };

async function noOverflow(page) {
  return page.evaluate(() => {
    const d = document.documentElement;
    const bad = [];
    for (const el of document.querySelectorAll('.si-root *')) {
      const r = el.getBoundingClientRect();
      if (r.width > 0 && r.right > window.innerWidth + 1) bad.push(`${el.tagName}.${el.className || ''}[${el.getAttribute('data-si-role') || ''}] right=${Math.round(r.right)}`);
    }
    return { scrollW: d.scrollWidth, innerW: window.innerWidth, bad: bad.slice(0, 5) };
  });
}

// the server changes the number of columns after the page got narrower: wait for the layout that stays
async function assertNoOverflow(page) {
  let o = await noOverflow(page);
  for (let k = 0; k < 25 && (o.bad.length || o.scrollW > o.innerW); k++) {
    await page.waitForTimeout(200);
    o = await noOverflow(page);
  }
  assert(o.scrollW <= o.innerW, `document scrollWidth ${o.scrollW} > viewport ${o.innerW}`);
  assert(o.bad.length === 0, `elements past the right edge: ${o.bad.join(', ')}`);
  return `scrollWidth ${o.scrollW} <= ${o.innerW}`;
}

async function canvasHasPixels(page) {
  // Read back the WebGL canvas through a 2-D copy: count non-uniform pixels.
  return page.evaluate(() => {
    const c = document.querySelector('.si-root [data-si-role="canvas"] canvas');
    const tmp = document.createElement('canvas');
    tmp.width = c.width; tmp.height = c.height;
    const g = tmp.getContext('2d');
    g.drawImage(c, 0, 0);
    const d = g.getImageData(0, 0, tmp.width, tmp.height).data;
    const seen = new Set();
    for (let i = 0; i < d.length; i += 4 * 97) seen.add(`${d[i]},${d[i + 1]},${d[i + 2]}`);
    return seen.size;
  });
}

async function waitPixels(page, timeout = 30000) {
  const t0 = Date.now();
  let n = 0;
  while (Date.now() - t0 < timeout) {
    n = await canvasHasPixels(page);
    if (n > 3) return n;
    await page.waitForTimeout(250);
  }
  throw new Error(`canvas looks blank after ${timeout} ms (${n} distinct sampled colors)`);
}

// Data marks (trajectories, colormaps, markers) are colorful while axes, grids, and text
// are grey, so counting saturated pixels inside a canvas region tells whether a plot was
// actually drawn there (a blank or unstyled axis has none).
const MAIN_REGION = [0.02, 0.04, 0.86, 0.6];   // main view above the time strip
async function chromaticPixels(page, region = MAIN_REGION) {
  return page.evaluate((reg) => {
    const c = document.querySelector('.si-root [data-si-role="canvas"] canvas');
    const tmp = document.createElement('canvas');
    tmp.width = c.width; tmp.height = c.height;
    const g = tmp.getContext('2d');
    g.drawImage(c, 0, 0);
    const x0 = Math.floor(reg[0] * c.width), y0 = Math.floor(reg[1] * c.height);
    const x1 = Math.floor(reg[2] * c.width), y1 = Math.floor(reg[3] * c.height);
    const d = g.getImageData(x0, y0, Math.max(1, x1 - x0), Math.max(1, y1 - y0)).data;
    let n = 0;
    for (let i = 0; i < d.length; i += 8) {
      const mx = Math.max(d[i], d[i + 1], d[i + 2]), mn = Math.min(d[i], d[i + 1], d[i + 2]);
      if (mx - mn > 45) n++;
    }
    return n;
  }, region);
}
// `region` may be a function, asked again on every try
async function waitChromatic(page, region = MAIN_REGION, min = 40, timeout = 45000) {
  const t0 = Date.now(), where = async () => (typeof region === 'function' ? await region() : region) || [0, 0, 0, 0];
  const first = await where();
  let n = 0, at = first;
  while (Date.now() - t0 < timeout) {
    at = await where();
    n = await chromaticPixels(page, at);
    if (n >= min) {
      if (process.env.SCIML_INSPECTOR_BROWSER_DEBUG && at.some((v, i) => Math.abs(v - first[i]) > 0.01)) console.error(`region moved: ${first.map(v => v.toFixed(2))} -> ${at.map(v => v.toFixed(2))}`);
      return n;
    }
    await page.waitForTimeout(300);
  }
  const show = r => r.map(v => v.toFixed(2)).join(' ');
  throw new Error(`region ${show(at)} (first ${show(first)}) looks empty after ${timeout} ms (${n} saturated pixels)`);
}

function srgbLum(rgb) {
  const f = c => { c /= 255; return c <= 0.03928 ? c / 12.92 : Math.pow((c + 0.055) / 1.055, 2.4); };
  return 0.2126 * f(rgb[0]) + 0.7152 * f(rgb[1]) + 0.0722 * f(rgb[2]);
}
function contrast(a, b) {
  const [x, y] = [srgbLum(a), srgbLum(b)].sort((p, q) => q - p);
  return (x + 0.05) / (y + 0.05);
}
async function themeContrasts(page) {
  const cols = await page.evaluate(() => {
    const parse = s => (s.match(/[\d.]+/g) || []).slice(0, 3).map(Number);
    const root = document.querySelector('.si-root');
    const cs = getComputedStyle(root);
    const sec = getComputedStyle(document.querySelector('.si-section'));
    const muted = getComputedStyle(document.querySelector('.si-section h3'));
    const btn = document.querySelector('[data-si-role="theme"]');
    const bcs = getComputedStyle(btn);
    return {
      fg: parse(cs.color), bg: parse(cs.backgroundColor),
      secBg: parse(sec.backgroundColor), muted: parse(muted.color),
      btnFg: parse(bcs.color), btnBg: parse(bcs.backgroundColor),
    };
  });
  return {
    body: contrast(cols.fg, cols.bg),
    section: contrast(cols.fg, cols.secBg),
    muted: contrast(cols.muted, cols.secBg),
    button: contrast(cols.btnFg, cols.btnBg),
  };
}

function problems(page) { return page.__problems.slice(); }
function assertClean(page) {
  const p = problems(page);
  assert(p.length === 0, p.join(' || '));
  return 'no console errors, page errors or failed requests';
}

// ---------------------------------------------------------------------------------------
// /phase: fresh load, encodings, expressions, frames, theme, reload, second tab

if (wanted('phase')) {
  const ctx = await browser.newContext();
  let page;
  await check('phase: fresh load renders WebGL canvas', async () => {
    page = await openPage(ctx, '/phase');
    const gl = await page.evaluate(() => {
      const c = document.createElement('canvas');
      return !!c.getContext('webgl2');
    });
    assert(gl, 'WebGL2 unavailable');
    // the first request for a fixture may still be compiling the scene serializer
    const n = await waitPixels(page, 90000);
    return `${n} distinct sampled colors`;
  });
  await check('phase: favicon is served (no 404)', async () => {
    const hrefs = await page.$$eval('link[rel="icon"]', ls => ls.map(l => l.href));
    assert(hrefs.length > 0, 'no <link rel=icon>');
    return hrefs.map(h => h.slice(0, 40)).join(' ');
  });
  await check('phase: no horizontal overflow at 1280px', () => assertNoOverflow(page));

  await check('phase: >= 4 consecutive encoding switches', async () => {
    const labels = await optionLabels(page, 'plot-encoding-1');
    assert(labels.length >= 3, `only ${labels.length} encodings`);
    const seq = [];
    // cycle through every non-expression encoding twice, ending back at the first
    const idxs = labels.map((l, i) => i).filter(i => !/expr/i.test(labels[i]));
    const order = [...idxs.slice(1), idxs[0], ...idxs.slice(1), idxs[0]];
    for (const i of order) {
      const before = await encodingOf(page);
      await selectIndex(page, 'plot-encoding-1', i);
      const after = await waitAttr(page, sel('plot-1'), 'data-encoding', v => v !== before);
      seq.push(after);
      await page.waitForTimeout(250);
    }
    assert(seq.length >= 4, `only ${seq.length} switches`);
    assert((await text(page, 'plot-error-1')) === '', 'view error after switching');
    assertClean(page);
    return seq.join(' -> ');
  });

  await check('phase: expression encoding without expression reverts with message', async () => {
    const labels = await optionLabels(page, 'plot-encoding-1');
    const ei = labels.findIndex(l => /expr/i.test(l));
    assert(ei >= 0, 'no expression encoding listed');
    const before = await encodingOf(page);
    await selectIndex(page, 'plot-encoding-1', ei);
    const msg = await waitText(page, 'plot-error-1', t => t.length > 0);
    assert((await encodingOf(page)) === before, 'encoding did not revert');
    return msg;
  });

  await check('phase: expression evaluates and drives the expr encoding', async () => {
    await fill(page, 'expr', 'x * y');
    await page.click(sel('expr-eval'));
    const status = await waitText(page, 'expr-status', t => /x \* y/.test(t));
    assert((await text(page, 'expr-error')) === '', 'unexpected expr error');
    // the "set an expression first" message from the previous check is resolved now
    await waitText(page, 'plot-error-1', t => t === '');
    const labels = await optionLabels(page, 'plot-encoding-1');
    await selectIndex(page, 'plot-encoding-1', labels.findIndex(l => /expr/i.test(l)));
    await waitAttr(page, sel('plot-1'), 'data-encoding', v => v === 'expr');
    await page.waitForTimeout(300);
    assert((await text(page, 'plot-error-1')) === '', 'view error on expr encoding');
    return status;
  });

  await check('phase: invalid / unsafe expressions are rejected', async () => {
    const out = [];
    for (const bad of ['x +', 'run(`ls`)', 'zz * 2']) {
      await fill(page, 'expr', bad);
      await page.click(sel('expr-eval'));
      out.push(await waitText(page, 'expr-error', t => t.length > 0));
      await page.click(sel('expr-clear'));
      await waitText(page, 'expr-error', t => t === '');
    }
    // clearing the expression while on the expr encoding must leave a valid encoding
    await page.waitForTimeout(300);
    assert((await encodingOf(page)) !== 'expr', 'still on expr encoding after clear');
    assertClean(page);
    return out.join(' | ');
  });

  await check('phase: Enter in the expression box evaluates it', async () => {
    await page.fill(sel('expr'), 'y - x');
    await page.press(sel('expr'), 'Enter');
    const s = await waitText(page, 'expr-status', t => /^y - x = /.test(t));
    await page.click(sel('expr-clear'));
    await waitText(page, 'expr-status', t => t === '');
    return s;
  });

  await check('phase: frame slider and step buttons move the cursor', async () => {
    const t0 = await text(page, 'status-text');
    await setRange(page, 'frame', 10);
    const t1 = await waitText(page, 'status-text', t => /frame 10\//.test(t));
    await page.click(sel('next'));
    const t2 = await waitText(page, 'status-text', t => /frame 11\//.test(t));
    await page.click(sel('prev'));
    await waitText(page, 'status-text', t => /frame 10\//.test(t));
    return `${t0} -> ${t1} -> ${t2}`;
  });

  await check('phase: canvas click selects a state and moves the clock; Clear empties the selection', async () => {
    const box = await page.$eval(`${sel('canvas')} canvas`, c => { const r = c.getBoundingClientRect(); return { x: r.x, y: r.y, w: r.width, h: r.height }; });
    const before = await text(page, 'selection');
    // click in the middle of the axis area where the trajectory lives
    await page.mouse.click(box.x + box.w * 0.45, box.y + box.h * 0.5);
    const after = await waitText(page, 'selection', t => t !== before, 8000);
    assert(/^A · t = /.test(after), after);
    assert((await page.$eval(sel('selection'), e => e.getAttribute('data-status'))) === 'present', 'status');
    const t = after.match(/t = ([-\d.e]+)/)[1];
    await waitText(page, 'status-text', s => s.startsWith(`t = ${t} `));
    await page.click(sel('selection-clear'));
    await waitText(page, 'selection', s => s === before);
    return after.split('\n')[0];
  });

  await check('phase: dark/light themes meet WCAG AA contrast', async () => {
    const out = [];
    for (let k = 0; k < 2; k++) {
      const th = await rootAttr(page, 'data-theme');
      const c = await themeContrasts(page);
      for (const [key, v] of Object.entries(c)) assert(v >= 4.5, `${th} ${key} contrast ${v.toFixed(2)} < 4.5`);
      out.push(`${th}: ` + Object.entries(c).map(([k2, v]) => `${k2} ${v.toFixed(1)}`).join(', '));
      await page.click(sel('theme'));
      await waitAttr(page, '.si-root', 'data-theme', v => v !== th);
      await page.waitForTimeout(300);
    }
    return out.join(' ; ');
  });

  await check('phase: export script and copy button', async () => {
    await page.click(sel('export'));
    const code = await waitText(page, 'export-code', t => t.length > 0);
    assert(/remake\(prob;/.test(code) && /solve\(/.test(code), 'script lacks remake/solve');
    assert(!/export failed/.test(code), code.slice(0, 200));
    await page.click(sel('copy'));
    await waitAttr(page, sel('copy'), 'data-copied', v => v === '1', 5000);
    await page.click(sel('export-patch'));
    const patch = await waitText(page, 'export-code', t => t.startsWith('p_patch'));
    return patch.split('\n')[0];
  });

  await check('phase: diagnostics list retcode and invariant drift', async () => {
    const d = await text(page, 'diagnostics');
    assert(/retcode/.test(d) && /Success/.test(d), d);
    assert(/drift/.test(d), 'no invariant drift line');
    return d.replace(/\n/g, ' / ');
  });

  await check('phase: page reload restores a working view', async () => {
    page.__problems.length = 0;
    await page.reload({ waitUntil: 'load' });
    await waitReady(page);
    const labels = await optionLabels(page, 'plot-encoding-1');
    await selectIndex(page, 'plot-encoding-1', 1);
    await waitAttr(page, sel('plot-1'), 'data-encoding', v => v.length > 0);
    const n = await waitPixels(page);
    assertClean(page);
    return `${labels.length} encodings, ${n} colors`;
  });

  await check('phase: second tab is an isolated session', async () => {
    const page2 = await openPage(ctx, '/phase');
    const enc1 = await encodingOf(page);
    const labels = await optionLabels(page2, 'plot-encoding-1');
    const target = labels.length - 2 >= 0 ? labels.length - 2 : 0;
    await selectIndex(page2, 'plot-encoding-1', target);
    await waitAttr(page2, sel('plot-1'), 'data-encoding', v => v !== enc1);
    await setRange(page2, 'frame', 20);
    await waitText(page2, 'status-text', t => /frame 20\//.test(t));
    await page.waitForTimeout(500);
    assert((await encodingOf(page)) === enc1, 'tab 1 encoding changed by tab 2');
    assert(!/frame 20\//.test(await text(page, 'status-text')), 'tab 1 frame changed by tab 2');
    assertClean(page2);
    await page2.close();
    return `tab1 ${enc1}, tab2 ${labels[target]}`;
  });

  await check('phase: at 1024px the canvas and controls sit side by side', async () => {
    await page.setViewportSize({ width: 1024, height: 768 });
    await page.waitForTimeout(600);
    const r = await page.evaluate(() => {
      const c = document.querySelector('.si-canvas').getBoundingClientRect();
      const s = document.querySelector('.si-sidebar').getBoundingClientRect();
      return { cr: c.right, sl: s.left, ct: c.top, st: s.top, cw: c.width, sw: s.width, sx: document.documentElement.scrollWidth };
    });
    assert(r.sl >= r.cr - 1 && Math.abs(r.st - r.ct) < 5, `stacked layout: ${JSON.stringify(r)}`);
    assert(r.sx <= 1024, `overflow ${r.sx}`);
    return `canvas ${Math.round(r.cw)}px | sidebar ${Math.round(r.sw)}px`;
  });
  await check('phase: narrow viewport (390px) has no horizontal overflow', async () => {
    await page.setViewportSize({ width: 390, height: 844 });
    await page.waitForTimeout(500);
    return assertNoOverflow(page);
  });
  await check('phase: zero console/page errors overall', async () => assertClean(page));
  await ctx.close();
}

// ---------------------------------------------------------------------------------------
// /plots: adding, replacing, linking, arranging and removing plots

if (wanted('plots')) {
  const ctx = await browser.newContext();
  let page;
  await check('plots: add up to four; the menu says what does not apply', async () => {
    page = await openPage(ctx, '/plots');
    await waitChromatic(page);
    assert((await plotKinds(page)) === 'phase,timeseries', await plotKinds(page));
    assert((await attrOf(page, 'plot-add-field', 'aria-disabled')) === 'true', 'Field can be added to an ODE');
    const why = await text(page, 'plot-add');
    assert(/Field needs a 2-D or 3-D field/.test(why), why);
    await page.click(sel('plot-add-phase'));
    // the first one compiles for seconds: the page says so and dims the plots meanwhile
    await waitAttr(page, '.si-stage', 'data-busy', v => v === '1', 5000);
    await waitKinds(page, 'phase,phase,timeseries');
    await waitAttr(page, '.si-stage', 'data-busy', v => v === '0');
    assert((await attrOf(page, 'plot-2', 'data-selected')) === '1', 'the new plot is not selected');
    await page.click(sel('plot-add-timeseries'));
    await page.waitForFunction(() => document.querySelectorAll('[data-si-role="plots"] > [data-kind]').length === 4, null, { timeout: 60000 });
    await waitText(page, 'plot-add', t => /up to 4 plots/.test(t));
    assert((await attrOf(page, 'plot-add-phase', 'aria-disabled')) === 'true', 'a fifth plot is offered');
    const n = await waitPlotsDrawn(page);
    await assertNoOverflow(page);
    assertClean(page);
    return `${await plotKinds(page)}: ${n} saturated pixels`;
  });
  await check('plots: each plot has its own encoding', async () => {
    await openSettings(page, 2);
    const labels = await optionLabels(page, 'plot-encoding-2');
    await selectIndex(page, 'plot-encoding-2', labels.findIndex(l => /speed/i.test(l)));
    await waitAttr(page, sel('plot-2'), 'data-encoding', v => v === 'speed');
    assert((await encodingOf(page, 1)) !== 'speed', 'plot 1 changed too');
    assert(!(await page.isVisible(sel('plot-encoding-1'))), 'settings of plot 1 are still shown');
    return `plot 1 ${await encodingOf(page, 1)}, plot 2 ${await encodingOf(page, 2)}`;
  });
  await check('plots: an unlinked plot keeps its own time and selection', async () => {
    await setRange(page, 'frame', 10);
    await waitText(page, 'status-text', t => /frame 10\//.test(t));
    await page.click(sel('plot-link-cursor-2'));
    await waitAttr(page, sel('plot-link-cursor-2'), 'aria-pressed', v => v === 'false');
    await page.click(sel('plot-link-selection-2'));
    await waitAttr(page, sel('plot-link-selection-2'), 'aria-pressed', v => v === 'false');
    await setRange(page, 'frame', 30);
    await waitText(page, 'status-text', t => /frame 30\//.test(t));
    const own = await waitText(page, 'plot-own-2', t => /stays at t = /.test(t));
    assert((await text(page, 'plot-own-1')) === '', 'plot 1 left the shared clock');
    await page.click(sel('plot-link-cursor-2'));
    await page.click(sel('plot-link-selection-2'));
    await waitText(page, 'plot-own-2', t => t === '');
    return own;
  });
  await check('plots: change a type, the layout, and remove plots', async () => {
    const before = await plotBoxes(page);
    await page.selectOption(sel('plot-type-2'), 'timeseries');
    await page.waitForFunction(() => document.querySelector('[data-si-role="plot-2"]').dataset.kind === 'timeseries', null, { timeout: 60000 });
    await page.selectOption(sel('plot-layout'), 'stack');
    await waitAttr(page, sel('plots'), 'data-layout', v => v === 'stack');
    await waitPlotsDrawn(page);
    const stacked = await plotBoxes(page);
    assert(stacked.every(b => Math.abs(b.w - stacked[0].w) < 1 && b.w > 1.5 * before[0].w), 'not one column');
    for (const left of [3, 2, 1]) {
      await page.click(sel('plot-remove-1'));
      await page.waitForFunction(n => document.querySelectorAll('[data-si-role="plots"] > [data-kind]').length === n, left, { timeout: 30000 });
    }
    assert((await page.$(sel('plot-remove-1'))) === null, 'the last plot can be removed');
    const n = await waitPlotsDrawn(page);
    assertClean(page);
    return `${await plotKinds(page)} left: ${n}`;
  });
  await check('plots: a reload opens the view as it was left; Reset goes back to the start', async () => {
    await setRange(page, 'frame', 12);
    await waitText(page, 'status-text', t => /frame 12\//.test(t));
    const left = await plotKinds(page);
    await page.reload({ waitUntil: 'load' });
    await waitReady(page);
    assert((await plotKinds(page)) === left, `${left} became ${await plotKinds(page)}`);
    await waitText(page, 'status-text', t => /frame 12\//.test(t));
    await page.click(sel('plot-reset'));
    await waitKinds(page, 'phase,timeseries');
    await waitPlotsDrawn(page);
    assertClean(page);
    return left;
  });
  await check('plots: a narrow page puts them in one column', async () => {
    await page.click(sel('plot-add-phase'));
    await waitKinds(page, 'phase,phase,timeseries');
    const wide = await plotBoxes(page);
    assert(Math.abs(wide[0].y - wide[1].y) < 1 && wide[1].x > wide[0].x, 'plots 1 and 2 are not side by side');
    await page.setViewportSize({ width: 390, height: 844 });
    await page.waitForFunction(() => {
      const r = [...document.querySelectorAll('[data-si-role="plots"] > [data-kind]')].map(e => e.getBoundingClientRect());
      return r.length === 3 && r[1].top > r[0].bottom - 1 && r[2].top > r[1].bottom - 1;
    }, null, { timeout: 20000 });
    await waitPlotsDrawn(page);
    await assertNoOverflow(page);
    assertClean(page);
    return 'restacked';
  });
  await ctx.close();
}

// ---------------------------------------------------------------------------------------
// /runs: several saved runs on one clock, and the workspace as code

if (wanted('runs')) {
  const ctx = await browser.newContext();
  let page;
  await check('runs: two saved runs share a clock; either can be the active one', async () => {
    page = await openPage(ctx, '/runs');
    await waitPlotsDrawn(page);
    assert((await attrOf(page, 'item-A', 'data-active')) === '1', 'A is not active');
    await waitValue(page, 'param-input-a', v => Number(v) === 1.5);
    await waitText(page, 'param-others-a', t => t === 'low a: 1.1');
    await page.click(sel('item-steer-B'));
    await waitAttr(page, sel('item-B'), 'data-active', v => v === '1');
    await waitValue(page, 'param-input-a', v => Number(v) === 1.1);      // the sliders follow the active run
    await waitText(page, 'param-others-a', t => t === 'A: 1.5');
    await setRange(page, 'frame', 900);                       // A runs to 10, B to 7
    const t = await waitText(page, 'frame-label', s => /low a covers only t = 0/.test(s));
    await page.click(sel('item-eye-A'));
    await waitAttr(page, sel('item-A'), 'data-visible', v => v === '0');
    await setRange(page, 'frame', 900);                       // the slider now covers B alone
    await waitText(page, 'frame-label', s => /frame \d+\//.test(s));
    await page.click(sel('item-eye-A'));
    assertClean(page);
    return t;
  });
  await check('runs: Export Workspace writes both runs and this arrangement', async () => {
    await page.click(sel('export-workspace'));
    const code = await waitText(page, 'export-code', t => /sol_B = let/.test(t));
    assert(/inspect\(\s*sol_A, sol_B;/.test(code) && /active = :B/.test(code) && /label = "low a"/.test(code), code.slice(-400));
    await page.click(sel('item-steer-A'));
    await waitText(page, 'export-stale', t => /Out of date/.test(t));
    await assertNoOverflow(page);
    assertClean(page);
    return code.split('\n')[0];
  });
  await ctx.close();
}

// ---------------------------------------------------------------------------------------
// /phase, /solve-slow, /solve-unknown: a finished run solved again with other values

if (wanted('solve')) {
  const ctx = await browser.newContext();
  const state = page => attrOf(page, 'solve', 'data-state');
  const waitState = (page, ok, ms) => waitAttr(page, sel('solve'), 'data-state', ok, ms);
  let page;
  await check('solve: moving a parameter shows an edited run in front of the original', async () => {
    page = await openPage(ctx, '/phase');
    await waitPlotsDrawn(page);
    assert(/does not store its solver options/.test(await text(page, 'solve-detail')), await text(page, 'solve-detail'));
    assert((await text(page, 'item-badge-A')) !== 'Exact', 'exact before the check');
    await setRange(page, 'param-a', 150);
    await letGo(page, 'param-a');
    await waitAttr(page, sel('item-A'), 'data-edited', v => v === '1', 30000);
    await waitState(page, v => v === 'done');
    const line = await waitText(page, 'solve-status', t => /^Solved in/.test(t));
    const src = await text(page, 'item-source-A');
    assert(/^edited · a 1\.5 → 2\.98$/.test(src), src);
    await waitText(page, 'plot-legend-1', t => /A, original \(faint\)/.test(t));
    await waitText(page, 'item-badge-A', t => t === 'Assumed options'); // they gave the unchanged run, no more
    assert(/^Keep as B$/.test(await text(page, 'solve-keep')), await text(page, 'solve-keep'));
    await waitChromatic(page);
    assertClean(page);
    return `${line} | ${src}`;
  });
  await check('solve: a quick run follows the slider while it is dragged', async () => {
    const version = async () => Number(await rootAttr(page, 'data-si-data-version'));
    const v0 = await version();
    // the pointer keeps moving until runs were drawn on the way, however busy the computer is
    let n = 0, moves = 0;
    for (; n < 2 && moves < 250; moves++) {
      await setRange(page, 'param-a', 60 + 5 * (moves % 12));
      await page.waitForTimeout(40);
      n = (await version()) - v0;
    }
    assert(n >= 2, `only ${n} redraws in ${moves} moves`);
    await setRange(page, 'param-a', 120);
    const src = await waitText(page, 'item-source-A', t => /a 1\.5 → 2\.38/.test(t));    // never let go
    return `${n} runs drawn in ${moves} moves; ${src}`;
  });
  await check('solve: a number, an initial value and a reset', async () => {
    await fill(page, 'param-input-b', '0.8');
    await waitText(page, 'item-source-A', t => /b 1\.0 → 0\.8/.test(t));
    await page.click(`${sel('initial-values')} > summary`);
    await fill(page, 'param-input-y', '2');
    await waitText(page, 'item-source-A', t => /y\(0\.0\) 1\.0 → 2\.0/.test(t));
    await page.click(sel('param-reset-a'));
    const src = await waitText(page, 'item-source-A', t => !/ a /.test(t));
    await waitValue(page, 'param-input-a', v => Number(v) === 1.5);
    return src;
  });
  await check('solve: the original can be hidden', async () => {
    const v = Number(await rootAttr(page, 'data-si-data-version'));
    await page.click(sel('item-eye-A'));
    await waitAttr(page, sel('item-A'), 'data-visible', x => x === '0');
    await waitAttr(page, '.si-root', 'data-si-data-version', x => Number(x) > v);
    await page.click(sel('item-eye-A'));
    await waitAttr(page, sel('item-A'), 'data-visible', x => x === '1');
    return 'hidden and shown';
  });
  await check('solve: back to the original, then keep an edited run', async () => {
    await page.click(sel('solve-reset'));
    await waitAttr(page, sel('item-A'), 'data-edited', v => v === '0');
    assert((await attrOf(page, 'item-A', 'data-active')) === '1', 'A is not active');
    for (const [p, v] of [['b', 1], ['y', 1]]) await waitValue(page, `param-input-${p}`, x => Number(x) === v);
    await waitText(page, 'frame-label', t => /frame \d+\//.test(t));
    await fill(page, 'param-input-a', '2');
    await waitAttr(page, sel('item-A'), 'data-edited', v => v === '1');
    await page.click(sel('solve-keep'));
    await waitAttr(page, sel('item-B'), 'data-active', v => v === '1');
    assert((await attrOf(page, 'item-A', 'data-edited')) === '0', 'A is still edited');
    await waitText(page, 'param-others-a', t => t === 'A: 1.5');
    await fill(page, 'param-input-a', '2.5');                            // B is edited in turn
    await waitAttr(page, sel('item-B'), 'data-edited', v => v === '1');
    await page.click(sel('export-workspace'));
    const code = await waitText(page, 'export-code', t => /sol_B_edited = let/.test(t));
    await assertNoOverflow(page);
    assertClean(page);
    return code.split('\n').filter(l => /remake/.test(l)).join(' | ');
  });
  await check('solve: a slider says its value, and the keyboard keeps its place', async () => {
    await fill(page, 'param-input-a', '2.6');
    await waitAttr(page, sel('param-a'), 'aria-valuetext', v => v === '2.6');
    assert((await page.getByRole('button', { name: 'Reset a to 2.0' }).count()) === 1, 'the reset button has no name');
    const went = [];
    await press(page, 'item-rename-A');
    await page.keyboard.type('low');
    await page.keyboard.press('Enter');
    await waitText(page, 'item-A', t => /low/.test(t));
    went.push(await waitFocus(page, r => r === 'item-rename-A'));
    await press(page, 'solve-keep');                                    // the button goes away
    await page.waitForSelector(sel('item-C'));
    went.push(await waitFocus(page, r => r === 'solve-status'));
    await press(page, 'item-steer-A');
    await waitAttr(page, sel('item-A'), 'data-active', v => v === '1');
    went.push(await waitFocus(page, r => r === 'item-steer-A'));
    await press(page, 'item-remove-C');
    await page.keyboard.press('Enter');                                 // asked twice
    await page.waitForSelector(sel('item-C'), { state: 'detached' });
    went.push(await waitFocus(page, r => /^item-.*-B$/.test(r)));       // the row that is now last
    // a click on the page takes the focus away on purpose
    await page.click('.si-header, header, .si-root h1, .si-title', { position: { x: 2, y: 2 } }).catch(() => page.mouse.click(2, 2));
    await press(page, 'item-steer-B');
    await waitAttr(page, sel('item-B'), 'data-active', v => v === '1');
    assertClean(page);
    return went.join(', ');
  });
  await check('solve: headers fit on narrow pages', async () => {
    await page.selectOption(sel('plot-type-1'), 'phase').catch(() => {});
    if (!(await page.$(sel('plot-3')))) { await page.click(sel('plot-add-stepsize')); await page.waitForSelector(sel('plot-3'), { timeout: 60000 }); }
    await fill(page, 'param-input-a', '2.2');
    await waitAttr(page, sel('item-B'), 'data-edited', v => v === '1');
    const legend = await waitText(page, 'plot-legend-3', t => /original \(faint\)/.test(t) && /B edited/.test(t));
    for (const width of [1400, 1024, 700, 360]) {
      await page.setViewportSize({ width, height: 800 });
      await page.waitForTimeout(400);
      await assertHeadersFit(page);
      await assertNoOverflow(page);
    }
    await page.setViewportSize({ width: 1280, height: 900 });
    return legend.replace(/\s+/g, ' ');
  });
  await check('solve: the time slider covers the edited run', async () => {
    await setRange(page, 'frame', 501);
    const t = await waitText(page, 'frame-label', s => /t = (4\.9|5\.0|5\.1|5 )/.test(s));
    await page.close();
    return t;
  });
  await check('solve: a slow run is solved when the slider is let go, and can be stopped', async () => {
    page = await openPage(ctx, '/solve-slow');
    await waitPlotsDrawn(page);
    const at = await page.$eval('[data-si-role^="param-input-p"]', e => e.dataset.siRole.replace('param-input-', ''));
    await setRange(page, `param-${at}`, 40);
    await page.waitForTimeout(500);
    assert((await state(page)) === 'idle', 'solving before it was let go');
    await waitText(page, 'solve-status', t => t === 'Let go to solve');
    await letGo(page, `param-${at}`);
    await waitState(page, v => v === 'solving');
    await page.waitForSelector(sel('solve-cancel'), { state: 'visible', timeout: 1000 });
    await page.click(sel('solve-cancel'));
    await waitState(page, v => v === 'cancelled', 1500);
    assert((await attrOf(page, 'item-A', 'data-edited')) === '0', 'a stopped run was shown');
    await waitText(page, 'solve-detail', t => /still show the original/.test(t));
    await setRange(page, `param-${at}`, 60);
    await letGo(page, `param-${at}`);
    await waitState(page, v => v === 'done', 15000);
    const line = await text(page, 'solve-status');
    assertClean(page);
    await page.close();
    return line;
  });
  await check('solve: options that cannot be guessed: the sliders are switched off, and what to pass', async () => {
    page = await openPage(ctx, '/solve-unknown');
    await waitPlotsDrawn(page);
    await page.click(sel('solve-check'));
    const why = await waitText(page, 'solve-detail', t => /solve_kwargs/.test(t), 30000);
    assert((await attrOf(page, 'solve-detail', 'data-level')) === 'warn', 'not a warning');
    await page.waitForFunction(s => document.querySelector(s).matches(':disabled'), sel('param-a'));
    assert(Number(await page.$eval(sel('param-input-a'), e => e.value)) === 1.5, 'no value of the run');
    await page.reload();                                                // known from the start now
    await waitReady(page);
    assert(/solve_kwargs/.test(await text(page, 'solve-unavailable')) && /a = 1\.5/.test(await text(page, 'params')), 'no reason after a reload');
    await assertNoOverflow(page);
    assertClean(page);
    return why;
  });
  await ctx.close();
}

// ---------------------------------------------------------------------------------------
// /lorenz: 3-D <-> 2-D projection switching

if (wanted('lorenz')) {
  const ctx = await browser.newContext();
  let page;
  await check('lorenz: projection switching 3D/2D x4', async () => {
    page = await openPage(ctx, '/lorenz');
    const labels = await optionLabels(page, 'plot-axes-1');
    assert(labels.length >= 2, `projection options: ${labels}`);
    const order = [1, 0, labels.length - 1, 0, 1];
    const seen = [];
    for (const i of order) {
      await selectIndex(page, 'plot-axes-1', i);
      await page.waitForTimeout(400);
      // the rebuilt axis must actually draw the trajectory (regression: blank after switch)
      const n = await waitChromatic(page);
      assert((await text(page, 'plot-error-1')) === '', 'view error');
      seen.push(`${labels[i]} (${n})`);
    }
    assertClean(page);
    return seen.join(' -> ');
  });
  await check('lorenz: encodings switch under 3D projection', async () => {
    await selectIndex(page, 'plot-axes-1', 0);
    const labels = await optionLabels(page, 'plot-encoding-1');
    const seq = [];
    for (const i of [1, 2, 0, 1]) {
      if (i >= labels.length || /expr/i.test(labels[i])) continue;
      await selectIndex(page, 'plot-encoding-1', i);
      await page.waitForTimeout(400);
      seq.push(await encodingOf(page));
    }
    assertClean(page);
    return seq.join(' -> ');
  });
  await ctx.close();
}

// ---------------------------------------------------------------------------------------
// /field (light theme) and /kymo

if (wanted('field')) {
  const ctx = await browser.newContext();
  let page;
  await check('field: light theme loads with encodings and range modes', async () => {
    page = await openPage(ctx, '/field');
    assert((await rootAttr(page, 'data-theme')) === 'light', 'fixture should start light');
    const labels = await optionLabels(page, 'plot-encoding-1');
    const seq = [];
    for (let k = 0; k < labels.length; k++) {
      if (/expr/i.test(labels[k])) continue;
      await selectIndex(page, 'plot-encoding-1', k);
      await page.waitForTimeout(350);
      seq.push(await encodingOf(page));
    }
    await selectIndex(page, 'plot-encoding-1', 0);
    for (const m of [1, 2, 0]) { await selectIndex(page, 'plot-range-1', m); await page.waitForTimeout(300); }
    await setRange(page, 'frame', 6);
    await waitText(page, 'status-text', t => /frame 6\//.test(t));
    assert((await text(page, 'plot-error-1')) === '', 'view error');
    assertClean(page);
    return seq.join(' -> ');
  });
  await check('field: expression over the field (u > u_mean)', async () => {
    await fill(page, 'expr', 'u > u_mean');
    await page.click(sel('expr-eval'));
    await waitText(page, 'expr-status', t => t.length > 0);
    const labels = await optionLabels(page, 'plot-encoding-1');
    await selectIndex(page, 'plot-encoding-1', labels.findIndex(l => /expr/i.test(l)));
    await waitAttr(page, sel('plot-1'), 'data-encoding', v => v === 'expr');
    assert((await text(page, 'expr-error')) === '', 'expr error');
    return await text(page, 'expr-status');
  });
  await check('field: a selected site follows the clock and adds its series', async () => {
    const box = await page.$eval(`${sel('canvas')} canvas`, c => { const r = c.getBoundingClientRect(); return { x: r.x, y: r.y, w: r.width, h: r.height }; });
    await page.mouse.click(box.x + box.w * 0.45, box.y + box.h * 0.35);
    const t = await waitText(page, 'selection', s => /^A · site \(/.test(s), 8000);
    const leg = await waitText(page, 'plot-legend-2', s => /selected: A u\[/.test(s));
    await setRange(page, 'frame', 3);
    const t2 = await waitText(page, 'selection', s => s !== t);
    const site = /site \(\d+, \d+\)/;
    assert(t2.match(site)[0] === t.match(site)[0], 'another site after scrubbing');
    await page.click(sel('selection-clear'));
    await waitText(page, 'plot-legend-2', s => !/selected/.test(s));
    return `${t.split('\n')[0]} | ${leg.split('\n').pop()}`;
  });
  await check('field: no overflow at 1280 and 390', async () => {
    await assertNoOverflow(page);
    await page.setViewportSize({ width: 390, height: 844 });
    await page.waitForTimeout(400);
    return assertNoOverflow(page);
  });
  await check('kymo: loads and switches encodings', async () => {
    const p = await openPage(ctx, '/kymo');
    const labels = await optionLabels(p, 'plot-encoding-1');
    for (const i of [1, 0, 1, 0]) { if (i < labels.length) { await selectIndex(p, 'plot-encoding-1', i); await p.waitForTimeout(300); } }
    assertClean(p);
    return labels.join(', ');
  });
  await ctx.close();
}

// ---------------------------------------------------------------------------------------
// /live: step, play/pause with ack, watch breakpoint, checkpoint/rewind, params, fork, items

if (wanted('live')) {
  const ctx = await browser.newContext();
  let page;
  const pill = sel('status');
  const tick = async () => Number(await page.$eval(pill, el => el.getAttribute('data-si-tick')));
  const acked = async () => Number(await page.$eval(pill, el => el.getAttribute('data-si-acked')));

  await check('live: loads paused with live controls', async () => {
    page = await openPage(ctx, '/live');
    assert((await rootAttr(page, 'data-si-live')) === '1', 'not a live view');
    const st = await page.$eval(pill, el => el.getAttribute('data-state'));
    assert(st === 'paused', `initial state ${st}`);
    return st;
  });
  await check('live: Step advances time and the browser acks the render tick', async () => {
    const t0 = await tick();
    const s0 = await text(page, 'status-text');
    for (let k = 0; k < 3; k++) await page.click(sel('step'));
    await waitAttr(page, pill, 'data-si-tick', v => Number(v) >= t0 + 3);
    await waitAttr(page, pill, 'data-si-acked', v => Number(v) >= t0 + 3);
    const s1 = await text(page, 'status-text');
    assert(s1 !== s0, 'status text did not change');
    return `${s0} -> ${s1}; tick ${await tick()} acked ${await acked()}`;
  });
  await check('live: invalid stride is rejected with a message', async () => {
    await fill(page, 'stride', '-3');
    const msg = await waitText(page, 'stride-error', t => t.length > 0);
    // the server puts the applied stride back in the field; typing before that echo lands races it
    await waitValue(page, 'stride', v => Number(v) === 1);
    await fill(page, 'stride', '2');
    await waitText(page, 'stride-error', t => t === '');
    return msg;
  });
  await check('live: watch breakpoint halts play', async () => {
    await fill(page, 'watch', 'x > 2');
    await page.click(sel('watch-set'));
    await waitText(page, 'watch-status', t => /Watching/.test(t));
    await page.click(sel('play'));
    await waitAttr(page, pill, 'data-state', v => v === 'breakpoint', 30000);
    const ws = await text(page, 'watch-status');
    assert(/Breakpoint/.test(ws), ws);
    // the browser kept up with the server: acked catches up to tick
    const t = await tick();
    await page.waitForFunction(([s, t]) => Number(document.querySelector(s).getAttribute('data-si-acked')) >= t, [pill, t], { timeout: 10000 });
    return ws;
  });
  await check('live: checkpoint, step, rewind', async () => {
    await page.click(sel('checkpoint'));
    const m = await waitText(page, 'live-message', t => /Checkpoint saved/.test(t));
    const s0 = await text(page, 'status-text');
    await page.click(sel('step'));
    await waitText(page, 'status-text', t => t !== s0);
    await page.click(sel('rewind'));
    await waitText(page, 'live-message', t => /Rewound/.test(t));
    return m;
  });
  await check('live: parameter edit is reflected in the parameter patch', async () => {
    const name = await page.$eval('.si-param', el => el.getAttribute('data-si-param'));
    await fill(page, `param-input-${name}`, '1.75');
    await page.waitForTimeout(400);
    assert((await page.$eval('.si-param', el => el.innerText)).indexOf('enter a finite') < 0, 'param error');
    await page.click(sel('export-patch'));
    const patch = await waitText(page, 'export-code', t => t.startsWith('p_patch'));
    assert(/1\.75/.test(patch), patch);
    return `${name}: ${patch}`;
  });
  await check('live: fork dialog previews an edit; Cancel leaves the items alone', async () => {
    assert((await page.$$('.si-item')).length === 1, 'one item expected before the fork');
    assert(!(await page.isVisible(sel('fork-panel'))), 'fork dialog open at start');
    await page.click(sel('fork-open'));
    await page.waitForSelector(sel('fork-panel'), { state: 'visible' });
    const title = await waitText(page, 'fork-title', t => /^Fork from A at t = /.test(t));
    await waitText(page, 'fork-preview', t => /No changes/.test(t));
    await fill(page, 'fork-param-b', '0.5');
    await waitText(page, 'fork-preview', t => /b 1\.0 → 0\.5/.test(t));
    assert((await text(page, 'fork-badge')) === 'Exact', 'fork badge');
    await assertNoOverflow(page);
    await page.click(sel('fork-cancel'));
    await page.waitForSelector(sel('fork-panel'), { state: 'hidden' });
    assert((await page.$$('.si-item')).length === 1, 'Cancel created an item');
    return title;
  });
  await check('live: a fork starts from now, or from the checkpoint where that is chosen', async () => {
    const ck = await waitText(page, 'checkpoint-text', t => /^Checkpoint of A: t = /.test(t));
    const at = ck.match(/t = ([^ ]+)\. Rewind/)[1];
    const s0 = await text(page, 'status-text');
    await page.click(sel('step'));
    await waitText(page, 'status-text', t => t !== s0);
    await page.click(sel('fork-open'));
    await page.waitForSelector(sel('fork-panel'), { state: 'visible' });
    const now = await waitText(page, 'fork-title', t => /^Fork from A at t = /.test(t) && !t.endsWith(`= ${at}`));
    await page.selectOption(sel('fork-from'), { index: 1 });
    const then_ = await waitText(page, 'fork-title', t => t.endsWith(`= ${at}`));
    await page.click(sel('fork-cancel'));
    await page.waitForSelector(sel('fork-panel'), { state: 'hidden' });
    return `${now} | ${then_}`;
  });
  await check('live: fork with an edit creates item B and steers it', async () => {
    await page.click(sel('fork-open'));
    await page.waitForSelector(sel('fork-panel'), { state: 'visible' });
    await waitValue(page, 'fork-param-b', v => Number(v) === 1);        // the cancelled edit is gone
    await fill(page, 'fork-param-b', '0.5');
    await waitText(page, 'fork-preview', t => /b 1\.0 → 0\.5/.test(t));
    await page.click(sel('fork-confirm'));
    await waitAttr(page, sel('item-B'), 'data-active', v => v === '1');
    assert((await page.$eval(sel('item-A'), e => e.getAttribute('data-active'))) === '0', 'A still active');
    const src = await text(page, 'item-source-B');
    assert(/^forked from A at t = .* · b 1\.0 → 0\.5$/.test(src), src);
    assert((await text(page, 'item-badge-B')) === 'Exact', 'badge B');
    await waitValue(page, 'param-input-b', v => Number(v) === 0.5);     // sliders follow the steered item
    await page.waitForSelector(sel('fork-panel'), { state: 'hidden', timeout: 5000 });   // closes right after the fork, a message later
    return `${src} | ${await text(page, 'live-message')}`;
  });
  await check('live: items can be hidden, shown and steered', async () => {
    const version = async () => Number(await rootAttr(page, 'data-si-data-version'));
    let v = await version();
    await page.click(sel('item-eye-A'));
    await waitAttr(page, sel('item-A'), 'data-visible', x => x === '0');
    await waitAttr(page, '.si-root', 'data-si-data-version', x => Number(x) > v);       // the list changes first, then the plots
    await page.click(sel('item-eye-A'));
    await waitAttr(page, sel('item-A'), 'data-visible', x => x === '1');
    await page.click(sel('item-eye-B'));                                // steered: always drawn
    await page.waitForTimeout(300);
    assert((await page.$eval(sel('item-B'), e => e.getAttribute('data-visible'))) === '1', 'steered item hidden');
    await page.click(sel('item-steer-A'));
    await waitAttr(page, sel('item-A'), 'data-active', x => x === '1');
    const msg = await waitText(page, 'live-message', t => /Steering A/.test(t));
    await waitValue(page, 'param-input-b', x => Number(x) === 1);
    await waitChromatic(page);
    return msg;
  });
  await check('live: scrubbing stops following; a time before the fork shows only the parent', async () => {
    const on = sel('follow-state');
    await page.click(sel('item-steer-B'));
    await waitAttr(page, sel('item-B'), 'data-active', x => x === '1');
    await waitAttr(page, on, 'data-on', x => x === '1');
    for (let k = 0; k < 3; k++) await page.click(sel('step'));
    const live = await waitText(page, 'status-text', t => /frame (\d+)\/\1$/.test(t));
    await setRange(page, 'frame', 1);
    const out = await waitText(page, 'status-text', t => /B covers only t = /.test(t));
    await waitAttr(page, on, 'data-on', x => x === '0');
    await page.click(sel('next'));                                      // one frame of the parent
    await waitText(page, 'status-text', t => t !== out && /B covers only/.test(t));
    const tk = await tick();
    await waitChromatic(page);
    await page.click(sel('step'));                                      // whoever presses Step wants to see the run
    await waitAttr(page, pill, 'data-si-tick', v => Number(v) > tk);
    await waitAttr(page, on, 'data-on', x => x === '1');
    await setRange(page, 'frame', 1);
    await waitAttr(page, on, 'data-on', x => x === '0');
    await page.click(sel('follow-live'));
    await waitText(page, 'status-text', t => /frame (\d+)\/\1$/.test(t));
    await waitAttr(page, on, 'data-on', x => x === '1');
    await assertNoOverflow(page);
    return `${live} -> ${out}`;
  });
  await check('live: a click tool edits the run and logs it', async () => {
    assert((await optionLabels(page, 'tool-1')).join() === 'Inspect,Perturb state,Set initial condition', 'tools');
    await selectIndex(page, 'tool-1', 1);
    assert((await text(page, 'tool-note-1')) === '', 'tool note');
    const box = await page.$eval(`${sel('canvas')} canvas`, c => { const r = c.getBoundingClientRect(); return { x: r.x, y: r.y, w: r.width, h: r.height }; });
    await page.mouse.click(box.x + box.w * 0.45, box.y + box.h * 0.4);
    const msg = await waitText(page, 'live-message', t => /^Perturbed state at t = /.test(t));
    await waitText(page, 'item-source-B', t => /set by click|edits/.test(t));
    await selectIndex(page, 'tool-1', 0);
    return msg;
  });
  await check('live: exporting a fork includes its parent', async () => {
    await page.click(sel('item-steer-B'));
    await waitAttr(page, sel('item-B'), 'data-active', x => x === '1');
    await page.click(sel('export'));
    const code = await waitText(page, 'export-code', t => /sol_A = solve/.test(t));
    assert(/copy\(sol_A\.u\[end\]\)/.test(code) && /b = 0\.5/.test(code), code);
    await page.click(sel('item-steer-A'));
    await waitText(page, 'export-stale', t => /Out of date/.test(t));
    return code.split('\n').slice(0, 2).join(' / ');
  });
  await check('live: play then pause', async () => {
    await fill(page, 'watch', '');
    await page.click(sel('watch-set'));
    await page.click(sel('play'));
    const st = await waitAttr(page, pill, 'data-state', v => v === 'running' || v === 'finished', 15000);
    if (st === 'running') {
      await page.click(sel('play'));
      await waitAttr(page, pill, 'data-state', v => v === 'paused' || v === 'finished', 15000);
    }
    return `reached ${st}, now ${await page.$eval(pill, el => el.getAttribute('data-state'))}`;
  });
  await check('live: plots can be added and removed while the run plays', async () => {
    const p2 = await openPage(ctx, '/live');
    await p2.click(sel('play'));
    await waitAttr(p2, pill, 'data-state', v => v === 'running' || v === 'finished');
    await p2.click(sel('plot-add-phase'));
    await waitKinds(p2, 'phase,phase,timeseries');
    await waitPlotsDrawn(p2);
    await p2.click(sel('plot-remove-1'));
    await waitKinds(p2, 'phase,timeseries');
    await waitPlotsDrawn(p2);
    const t = await p2.$eval(pill, el => el.getAttribute('data-si-tick'));
    await p2.waitForFunction(([s, t]) => Number(document.querySelector(s).getAttribute('data-si-acked')) >= Number(t), [pill, t], { timeout: 15000 });
    assertClean(p2);
    const st = await p2.$eval(pill, el => el.getAttribute('data-state'));
    await p2.close();
    return `${st}, tick ${t}`;
  });
  await check('live: export script lowers to remake/solve', async () => {
    await page.click(sel('export'));
    // an earlier export is still shown, marked out of date: wait for the fresh one
    await waitText(page, 'export-stale', t => t === '');
    const code = await waitText(page, 'export-code', t => /remake\(prob;/.test(t));
    // stepping changes the run: the shown script is marked out of date until re-exported
    await page.click(sel('step'));
    const note = await waitText(page, 'export-stale', t => /Out of date/.test(t));
    await page.click(sel('export'));
    await waitText(page, 'export-stale', t => t === '');
    return code.split('\n').slice(0, 2).join(' / ') + ' | ' + note;
  });
  await check('live: second tab has an independent controller', async () => {
    const p2 = await openPage(ctx, '/live');
    const st2 = await p2.$eval(pill, el => el.getAttribute('data-state'));
    const s2 = await text(p2, 'status-text');
    assert(st2 === 'paused', `second tab state ${st2}`);
    assert(/t = 0\.0/.test(s2), `second tab not at t0: ${s2}`);
    await p2.click(sel('step'));
    await waitText(p2, 'status-text', t => t !== s2);
    assertClean(p2);
    await p2.close();
    return s2;
  });
  await check('live: no overflow, zero errors', async () => {
    await assertNoOverflow(page);
    return assertClean(page);
  });
  await ctx.close();
}

// ---------------------------------------------------------------------------------------
// keyboard, wheel, names and layout
if (wanted('ui')) {
  const ctx = await browser.newContext();
  const page = await openPage(ctx, '/live');
  for (let k = 0; k < 6; k++) await page.click(sel('step'));
  await waitChromatic(page);
  // the canvas alone: the page around it is drawn with differences of one shade now and then
  const shot = () => page.evaluate(() => { const c = document.querySelector('.si-figure canvas'), t = document.createElement('canvas'); t.width = c.width; t.height = c.height; t.getContext('2d').drawImage(c, 0, 0); return t.toDataURL(); });
  // the first update of a kind compiles for seconds, so wait for the picture and not for a time
  const until = async (ok, what) => {
    for (let k = 0; k < 60; k++) { if (ok(await shot())) return; await page.waitForTimeout(300); }
    throw new Error(what);
  };
  const settled = async () => { let a = ''; for (let same = 0; same < 10;) { const b = await shot(); same = b === a ? same + 1 : 0; a = b; await page.waitForTimeout(300); } return a; };
  await check('ui: Tab leaves the plots', async () => {
    await page.focus(`${sel('canvas')} canvas`);
    await page.keyboard.press('Tab');
    const at = await page.evaluate(() => document.activeElement.tagName + ' ' + (document.activeElement.dataset.siRole || ''));
    assert(!/^(CANVAS|BODY)/.test(at), `focus is on ${at}`);
    return at;
  });
  await check('ui: every control has a name', async () => {
    const bad = await page.$$eval('.si-root input, .si-root select, .si-root button', els => els.filter(e => !(e.getAttribute('aria-label') || e.innerText.trim() || (e.labels && e.labels.length))).map(e => e.outerHTML.slice(0, 120)));
    assert(bad.length === 0, bad.join(' | '));
  });
  await check('ui: the wheel scrolls the page, with Ctrl it zooms, Fit shows all again', async () => {
    await page.setViewportSize({ width: 1280, height: 420 });
    await page.waitForTimeout(600);
    const box = await (await page.$(sel('canvas'))).boundingBox();
    await page.mouse.move(box.x + 200, box.y + 200);
    const blur = () => page.evaluate(() => document.activeElement.blur());   // focus rings are in the picture too
    await blur();
    const full = await settled();
    await page.evaluate(() => window.scrollTo(0, 0));
    await page.mouse.wheel(0, 120);
    await page.waitForFunction(() => window.scrollY > 50, null, { timeout: 5000 });
    await page.waitForTimeout(600);                                     // the end of the smooth scroll
    await page.evaluate(() => window.scrollTo(0, 0));
    await page.waitForTimeout(500);
    assert((await shot()) === full, 'a plain wheel changed the plot');
    const y0 = await page.evaluate(() => window.scrollY);              // a picture of the canvas may scroll to it
    await page.keyboard.down('Control');
    await page.mouse.wheel(0, -240);
    await page.keyboard.up('Control');
    await page.waitForTimeout(800);
    const y = await page.evaluate(() => window.scrollY);
    assert(y === y0, `Ctrl + wheel scrolled from ${y0} to ${y}`);
    await page.mouse.move(5, 5);
    await until(p => p !== full, 'Ctrl + wheel did not zoom');
    await page.click(sel('plot-fit-1'));
    await page.click(sel('plot-fit-2'));
    await blur();
    await page.mouse.move(5, 5);
    await until(p => p === full, 'Fit did not restore the view');
  });
  await check('ui: the plots use the width, and the controls beside them scroll on their own', async () => {
    for (const width of [1280, 1920]) {
      await page.setViewportSize({ width, height: 900 });
      await page.waitForTimeout(700);
      const r = await page.evaluate(() => {
        const b = s => document.querySelector(s).getBoundingClientRect(), side = document.querySelector('.si-sidebar');
        return { canvas: b('.si-canvas').width, drawn: b('.si-figure canvas').width, plots: b('.si-canvas').height, side: b('.si-sidebar').height, scrolls: side.scrollHeight > side.clientHeight, page: document.documentElement.scrollWidth };
      });
      assert(r.canvas > width - 312 - 80 && r.drawn > r.canvas - 6, `width ${JSON.stringify(r)}`);
      assert(Math.abs(r.side - r.plots) < 2 && r.scrolls, `height ${JSON.stringify(r)}`);
      assert(r.page <= width, `page overflows: ${r.page}`);
    }
  });
  await check('ui: the fork panel takes the keyboard and gives it back', async () => {
    await page.focus(sel('fork-open'));
    await page.keyboard.press('Enter');
    await page.waitForSelector(sel('fork-panel'), { state: 'visible' });
    await page.waitForFunction(() => /^fork-param-/.test(document.activeElement.dataset.siRole || ''), null, { timeout: 5000 });
    await page.keyboard.press('Escape');
    await page.waitForSelector(sel('fork-panel'), { state: 'hidden' });
    await page.waitForFunction(() => document.activeElement.dataset.siRole === 'fork-open', null, { timeout: 5000 });
  });
  await check('ui: a finished run says Restart and runs again with the current parameters', async () => {
    const p = await openPage(ctx, '/live');
    const label = async want => p.waitForFunction(([s, w]) => document.querySelector(s).innerText.trim() === w, [sel('play'), want], { timeout: 15000 });
    await label('Play');
    assert(/^Checkpoint of A: its start, t = 0\.0\./.test(await text(p, 'checkpoint-text')), await text(p, 'checkpoint-text'));
    await fill(p, 'param-input-a', '1.8');
    await fill(p, 'stride', '1000');
    await p.click(sel('step'));
    await label('Restart');
    await fill(p, 'stride', '1');
    await p.click(sel('play'));
    const msg = await waitText(p, 'live-message', t => /^Restarted A from t = 0\.0 with the current parameters/.test(t));
    await label('Restart');                                             // it played to the end again
    await waitText(p, 'item-source-A', t => /a 1\.5 → 1\.8 at t = 0\.0/.test(t));
    await p.click(sel('rewind'));
    await waitText(p, 'live-message', t => /^Rewound A to t = 0\.0; dropped/.test(t));
    await waitValue(p, 'param-input-a', v => Number(v) === 1.5);
    await label('Play');
    assertClean(p);
    await p.close();
    return msg;
  });
  await check('ui: parameters come before the plot settings; the rest is folded until needed', async () => {
    const p = await openPage(ctx, '/live', { unfold: false });
    const order = await p.$$eval('.si-sidebar > .si-section', els => els.map(e => e.dataset.siSection).join());
    assert(order === 'live,time,items,parameters,plot-settings,selection,expression,diagnostics,export', order);
    const open = () => p.$$eval('details.si-section', els => els.filter(e => e.open).map(e => e.dataset.siSection).join());
    assert((await open()) === '', `open at the start: ${await open()}`);
    await p.click('[data-si-section="expression"] > summary');
    await fill(p, 'expr', 'x * y');
    await waitText(p, 'expr-status', t => /x \* y = /.test(t));
    assert(/x \* y/.test(await p.$eval('[data-si-section="expression"] > summary', e => e.innerText)), 'no note on the closed section');
    assertClean(p);
    await p.close();
    // a drifting invariant is a warning: the diagnostics are open
    const w = await openPage(ctx, '/phase', { unfold: false });
    assert(await w.$eval('[data-si-section="diagnostics"]', e => e.open), 'a warning is hidden');
    const note = await w.$eval('[data-si-section="diagnostics"] > summary', e => e.innerText);
    await w.close();
    return note;
  });
  await check('ui: on a page of its own the view fills the window; the height settles', async () => {
    const p = await openPage(ctx, '/live');
    const bottom = () => p.evaluate(() => ({ gap: window.innerHeight - document.querySelector('.si-root').getBoundingClientRect().bottom, over: document.documentElement.scrollHeight - window.innerHeight, fig: document.querySelector('.si-figure canvas').getBoundingClientRect().height, lang: document.documentElement.lang }));
    const seen = [];
    for (const height of [1000, 1200, 850]) {
      await p.setViewportSize({ width: 1400, height });
      // a busy machine takes longer to answer a new size; after that nothing may move any more
      await p.waitForTimeout(500);
      for (let k = 0; k < 50 && Math.abs((await bottom()).gap) >= 6; k++) await p.waitForTimeout(100);
      await p.waitForTimeout(700);
      const a = await bottom();
      await p.waitForTimeout(700);
      const b = await bottom();
      assert(Math.abs(a.gap) < 6 && a.over <= 0 && a.fig === b.fig, `${height}: ${JSON.stringify([a, b])}`);
      assert(a.lang === 'en', 'no language');
      seen.push(Math.round(a.fig));
    }
    for (let k = 0; k < 6; k++) await p.click(sel('step'));
    await waitChromatic(p);
    assertClean(p);
    await p.close();
    return seen.join();
  });
  await check('ui: plots are drawn once, at their final size, with the axes at the data', async () => {
    const seen = [];
    for (const [width, height] of [[1440, 1000], [390, 800]]) {
      const p = await ctx.newPage();
      await p.setViewportSize({ width, height });
      // every size the drawing has from the moment it replaces the spinner
      await p.addInitScript(() => {
        window.__sizes = [];
        const look = () => {
          const c = document.querySelector('.si-figure canvas');
          if (c && !document.querySelector('.si-figure .wglmakie-spinner')) {
            const s = `${c.width}x${c.height}`;
            if (window.__sizes[window.__sizes.length - 1] !== s) window.__sizes.push(s);
          }
          requestAnimationFrame(look);
        };
        requestAnimationFrame(look);
      });
      await p.goto(base + '/live', { waitUntil: 'load' });
      await p.waitForFunction(() => window.__sizes.length > 0, null, { timeout: 60000 });
      const first = await p.locator('.si-figure').screenshot();
      await waitReady(p);
      await p.waitForTimeout(1500);
      const last = await p.locator('.si-figure').screenshot();
      const sizes = await p.evaluate(() => window.__sizes);
      assert(sizes.length === 1, `drawn at ${sizes.join(', then ')}`);
      assert(first.equals(last), `${width}: the first picture is not the final one`);
      seen.push(sizes[0]);
      await p.close();
    }
    return seen.join();
  });
  await check('ui: a narrow page keeps Play and the time in view, and the parameters follow the plots', async () => {
    const p = await openPage(ctx, '/live', { width: 390, height: 800 });
    const inView = role => p.$eval(sel(role), e => { const r = e.getBoundingClientRect(); return r.height > 0 && r.top >= 0 && r.bottom <= window.innerHeight; });
    for (const y of [0, 500, 5000]) {
      await p.evaluate(v => window.scrollTo(0, v), y);
      await p.waitForTimeout(200);
      assert((await inView('bar-play')) && (await inView('bar-time')), `the bar is out of view at ${y}`);
    }
    const y = await p.evaluate(() => [...document.querySelectorAll('.si-sidebar > .si-section')].sort((a, b) => a.getBoundingClientRect().top - b.getBoundingClientRect().top).map(e => e.dataset.siSection)[0]);
    assert(y === 'parameters', `first below the plots: ${y}`);
    const t0 = await text(p, 'bar-time');
    await p.click(sel('bar-step'));
    await waitText(p, 'bar-time', t => t !== t0);
    await p.click(sel('bar-play'));
    await waitAttr(p, sel('status'), 'data-state', v => v === 'finished' || v === 'running');
    await assertNoOverflow(p);
    assertClean(p);
    await p.setViewportSize({ width: 1280, height: 900 });
    await p.waitForSelector(sel('bar'), { state: 'hidden' });
    await p.close();
    return y;
  });
  await check('ui: on a narrow page the legend gets lines of its own above the plot', async () => {
    const p = await openPage(ctx, '/runs', { width: 390, height: 800 });
    await waitPlotsDrawn(p);
    const look = k => p.$eval(sel(`plot-head-${k}`), h => {
      const r = h.getBoundingClientRect(), spans = [...h.querySelectorAll('.si-legend > span')];
      return { h: r.height, text: spans.map(e => e.innerText.trim()), hidden: spans.filter(e => { const q = e.getBoundingClientRect(); return q.right > r.right + 1 || q.bottom > r.bottom + 1; }).length };
    });
    const narrow = await look(2);
    assert(narrow.h > 40 && narrow.text.length === 3 && narrow.hidden === 0, JSON.stringify(narrow));
    // the figure leaves room for it: nothing of the plot is drawn under the header
    const [, b] = await plotBoxes(p);
    const under = await chromaticPixels(p, [b.x / b.W, (b.y + 2) / b.H, (b.x + b.w) / b.W, (b.y + narrow.h) / b.H]);
    assert(under === 0, `${under} colored pixels under the header`);
    await assertNoOverflow(p);
    await p.setViewportSize({ width: 1400, height: 900 });
    await p.waitForFunction(s => document.querySelector(s).getBoundingClientRect().height === 32, sel('plot-head-2'), { timeout: 10000 });
    const wide = await look(2);
    assert(wide.hidden === 0, JSON.stringify(wide));
    assertClean(p);
    await p.close();
    return JSON.stringify(narrow);
  });
  await check('ui: controls are at least 24 px, and names say which plot', async () => {
    for (const route of ['/live', '/ensemble', '/field']) {
      const p = await openPage(ctx, route);
      const small = await p.$$eval('.si-root button, .si-root input, .si-root select, .si-root summary', els => els.map(e => [e, e.getBoundingClientRect()]).filter(([, r]) => r.width > 0 && (r.width < 24 || r.height < 24)).map(([e, r]) => `${e.dataset.siRole || e.tagName} ${r.width}x${r.height}`));
      assert(small.length === 0, `${route}: ${small.join(', ')}`);
      const names = await p.$$eval('[data-si-role="plots"] button, [data-si-role="plots"] select', els => els.map(e => e.getAttribute('aria-label')));
      assert(new Set(names).size === names.length, `${route}: ${names.join(' | ')}`);
      assert(/^Plots: 1 .*, 2 Time series$/.test(await p.$eval(`${sel('canvas')} canvas`, e => e.getAttribute('aria-label'))), 'name of the canvas');
      await p.close();
    }
  });
  await check('ui: a link button shows whether the plot shares the time', async () => {
    const p = await openPage(ctx, '/phase');
    const b = sel('plot-link-cursor-1'), icons = () => p.$$eval(`${b} .si-icon`, els => els.map(e => e.dataset.icon).join());
    assert((await icons()) === 'clock,linked', await icons());
    await p.click(b);
    await waitAttr(p, b, 'aria-pressed', v => v === 'false');
    await p.waitForFunction(s => document.querySelector(s).dataset.icon === 'unlinked', `${b} .si-icon + .si-icon`);
    const w = await p.$eval(`${b} .si-icon`, e => { const r = e.getBoundingClientRect(); return r.width * r.height; });
    assert(w > 100, 'no icon');
    await p.click(b);
    await waitAttr(p, b, 'aria-pressed', v => v === 'true');
    assertClean(p);
    await p.close();
  });
  await check('ui: Copy says what happened', async () => {
    const p = await openPage(ctx, '/phase');
    const said = want => p.waitForFunction(([s, w]) => document.querySelector(s).innerText.startsWith(w), [sel('copy'), want], { timeout: 5000 });
    await p.evaluate(() => { window.taken = null; Object.defineProperty(navigator, 'clipboard', { configurable: true, value: { writeText: async t => { window.taken = t; } } }); });
    await p.click(sel('copy'));
    await said('Nothing to copy');
    await p.click(sel('export'));
    const code = await waitText(p, 'export-code', t => /remake/.test(t));
    await p.click(sel('copy'));
    await said('Copied');
    assert((await p.evaluate(() => window.taken)).trim() === code, 'another text was copied');
    await p.evaluate(() => { navigator.clipboard.writeText = async () => { throw new Error('denied'); }; document.execCommand = () => false; });
    await p.click(sel('copy'));
    await said('Not copied');
    assert((await p.evaluate(() => window.getSelection().toString())).trim() === code, 'the text is not selected');
    await p.close();
  });
  await check('ui: a typed parameter outside the range extends the slider', async () => {
    const p = await openPage(ctx, '/live');
    await fill(p, 'param-input-a', '6');
    await waitValue(p, 'param-input-a', v => Number(v) === 6);
    await p.waitForFunction(s => { const e = document.querySelector(s); const x = Number(e.value) / Number(e.max); return x > 0.75 && x < 0.85; }, sel('param-a'), { timeout: 5000 });
    assertClean(p);
    await p.close();
  });
  await check('ui: runs are renamed in place and removed after asking', async () => {
    const p = await openPage(ctx, '/live');
    for (let k = 0; k < 5; k++) await p.click(sel('step'));
    await p.click(sel('fork-open'));
    await p.waitForSelector(sel('fork-panel'), { state: 'visible' });
    await p.click(sel('fork-confirm'));
    await waitAttr(p, sel('item-B'), 'data-active', v => v === '1');
    await p.click(sel('item-rename-A'));
    await p.waitForFunction(() => document.activeElement.dataset.siRole === 'item-name-A');
    await p.keyboard.press('Escape');
    assert((await text(p, 'item-steer-A')) === 'A', 'Escape renamed the run');
    await p.click(sel('item-rename-A'));
    await p.keyboard.type('baseline');
    await p.keyboard.press('Enter');
    await waitText(p, 'item-steer-A', t => t === 'baseline');
    await waitText(p, 'plot-legend-1', t => /baseline/.test(t));
    assert((await p.$(sel('item-remove-B'))) === null, 'the steered run can be removed');
    await p.click(sel('item-remove-A'));
    assert(/Remove\?/.test(await text(p, 'item-remove-A')), 'removed without asking');
    await p.click(sel('item-remove-A'));
    await p.waitForSelector(sel('item-A'), { state: 'detached' });
    await waitText(p, 'plot-legend-2', t => !/baseline/.test(t));
    await assertNoOverflow(p);
    assertClean(p);
    await p.close();
  });
  await check('ui: the keys of the time slider move by frames', async () => {
    const frame = async p => Number((await text(p, 'status-text')).match(/frame (\d+)\//)[1]);
    for (const route of ['/phase', '/runs', '/live']) {
      const p = await openPage(ctx, route);
      if (route === '/runs') { await p.click(sel('item-steer-A')); }
      if (route === '/live') { await fill(p, 'stride', '30'); await p.click(sel('step')); await waitText(p, 'status-text', t => /frame 31\/31/.test(t)); }
      await p.focus(sel('frame'));
      const press = async (key, want) => { await p.keyboard.press(key); await waitText(p, 'status-text', t => new RegExp(`frame ${want}/`).test(t)).catch(e => { throw new Error(`${route} ${key}: ${e.message}`); }); };
      await press('Home', 1);
      for (let k = 2; k <= 6; k++) await press('ArrowRight', k);
      await press('PageUp', 16);
      await press('ArrowDown', 15);
      await press('PageDown', 5);
      const n = (await text(p, 'status-text')).match(/\/(\d+)/)[1];
      await press('End', n);
      assert((await attrOf(p, 'frame', 'aria-valuetext')) === (await text(p, 'status-text')), 'the slider does not read out the time');
      if (route === '/live') await waitAttr(p, sel('follow-state'), 'data-on', v => v === '1');
      assertClean(p);
      await p.close();
    }
  });
  await ctx.close();
}

// /live-dde, /live-dae, /live-dae-fix: what the fork dialog says for problems that need more
// than their current state to restart

if (wanted('fork')) {
  const ctx = await browser.newContext();
  const openFork = async (page, steps) => {
    for (let k = 0; k < steps; k++) await page.click(sel('step'));
    await page.click(sel('fork-open'));
    await page.waitForSelector(sel('fork-panel'), { state: 'visible' });
  };
  await check('fork: a delay problem names the history it continues from', async () => {
    const p = await openPage(ctx, '/live-dde');
    await openFork(p, 5);
    const h = await waitText(p, 'fork-history', t => /history from A on \[0\.0, /.test(t));
    await fill(p, 'fork-param-p[2]', '1.4');
    await waitText(p, 'fork-preview', t => /constant_lags stay 1\.0/.test(t));
    await p.click(sel('fork-confirm'));
    const src = await waitText(p, 'item-source-B', t => /history from A$/.test(t));
    await p.click(sel('step'));
    await assertNoOverflow(p);
    assertClean(p);
    await p.close();
    return `${h} | ${src}`;
  });
  await check('fork: where the constraint is only checked, an edit that breaks it is refused with a way out', async () => {
    const p = await openPage(ctx, '/live-dae');
    await openFork(p, 3);
    await waitText(p, 'fork-init', t => /checked, not re-solved/.test(t));
    await fill(p, 'fork-param-p[1]', '1.3');
    const msg = await waitText(p, 'fork-error', t => /BrownFullBasicInit/.test(t));
    await p.click(sel('fork-confirm'));
    await p.waitForTimeout(400);
    assert(await p.isVisible(sel('fork-panel')), 'dialog closed on a refused fork');
    assert((await p.$$('.si-item')).length === 1, 'refused fork created an item');
    await fill(p, 'fork-param-p[1]', '1');
    await waitText(p, 'fork-error', t => t === '');
    assertClean(p);
    await p.close();
    return msg;
  });
  await check('fork: an edited DAE shows how far its algebraic states move', async () => {
    const p = await openPage(ctx, '/live-dae-fix');
    await openFork(p, 3);
    await fill(p, 'fork-param-p[1]', '1.3');
    const prev = await waitText(p, 'fork-preview', t => /re-solved with BrownFullBasicInit \(max Δ /.test(t));
    await p.click(sel('fork-confirm'));
    await waitAttr(p, sel('item-B'), 'data-active', v => v === '1');
    await waitText(p, 'diagnostics', t => /reinit/.test(t));
    assertClean(p);
    await p.close();
    return prev;
  });
  await ctx.close();
}

// ---------------------------------------------------------------------------------------
// /ensemble: parameter-sweep explorer (Parameter map, Distribution, Compare, Thumbnails, time plot)

if (wanted('ensemble')) {
  const ctx = await browser.newContext();
  let page;
  const headline = 'plot-headline-3';
  await check('ensemble: loads with parameter map and time plot drawn', async () => {
    page = await openPage(ctx, '/ensemble');
    assert((await rootAttr(page, 'data-si-adapter')) === 'EnsembleAdapter', 'adapter attr');
    assert((await plotKinds(page)) === 'map,timeseries', await plotKinds(page));
    const n = await waitPlotsDrawn(page);
    await assertNoOverflow(page);
    return `${n} saturated pixels`;
  });
  await check('ensemble: >= 4 consecutive plot type changes all draw', async () => {
    const seq = [];
    for (const kind of ['distribution', 'compare', 'thumbnails', 'map', 'compare', 'distribution', 'map']) {
      await page.selectOption(sel('plot-type-1'), kind);
      await waitKinds(page, `${kind},timeseries`);
      const n = await waitPlotsDrawn(page);
      assert((await text(page, 'plot-error-1')) === '', await text(page, 'plot-error-1'));
      seq.push(`${kind}(${n})`);
    }
    assertClean(page);
    return seq.join(' -> ');
  });
  await check('ensemble: selecting conditions and members drives the comparison', async () => {
    await page.click(sel('plot-add-distribution'));
    await waitKinds(page, 'map,distribution,timeseries');
    await page.click(sel('plot-add-compare'));
    await waitKinds(page, 'map,distribution,compare,timeseries');
    await page.click(sel('condition-5'));
    await waitText(page, headline, t => /minus #5\b/.test(t));
    await page.click(sel('condition-9'));
    const h = await waitText(page, headline, t => /#5 minus #9\b/.test(t));
    const d = await waitText(page, 'diagnostics', t => /#9 retcode/.test(t));
    assert(/member #9/.test(await text(page, 'selection')), await text(page, 'selection'));
    await waitPlotsDrawn(page);
    return h;
  });
  await check('ensemble: a condition with one member is one row: its color is the metric, and it can be hidden', async () => {
    const rows = await page.$$eval('.si-condition', els => els.map(e => ({ h: e.getBoundingClientRect().height, on: e.dataset.active, color: e.querySelector('.si-swatch').style.background })));
    assert(rows.length === 12 && rows.every(r => r.h < 32), JSON.stringify(rows));
    assert(rows.map(r => r.on).join('') === '000000001000', 'the selected row is not marked');
    assert(new Set(rows.map(r => r.color)).size > 6, `colors ${JSON.stringify(rows.map(r => r.color))}`);
    assert((await page.$$('[data-si-role^="condition-expand-"]')).length === 0, 'a single member can be expanded');
    await page.click(sel('condition-eye-3'));
    await page.waitForFunction(() => document.querySelectorAll('.si-condition')[2].dataset.visible === '0');
    await page.click(sel('condition-eye-3'));
    await page.waitForFunction(() => document.querySelectorAll('.si-condition')[2].dataset.visible === '1');
    return rows[2].color;
  });
  await check('ensemble: clicking a member on the map selects it everywhere', async () => {
    const box = await page.$eval(`${sel('canvas')} canvas`, c => { const r = c.getBoundingClientRect(); return { x: r.x, y: r.y }; });
    const p = (await plotBoxes(page))[0];
    let hit = null;
    // member screen positions are not exposed, so scan the plot until a click lands
    outer: for (let fy = 0.2; fy < 0.85; fy += 0.05) {
      for (let fx = 0.14; fx < 0.8; fx += 0.05) {
        const before = await text(page, 'selection');
        await page.mouse.click(box.x + p.x + p.w * fx, box.y + p.y + p.h * fy);
        await page.waitForTimeout(120);
        const after = await text(page, 'selection');
        if (after !== before && /member #(\d+)/.test(after)) { hit = after; break outer; }
      }
    }
    assert(hit, 'no member hit on the parameter map');
    const k = Number(hit.match(/member #(\d+)/)[1]);
    await waitText(page, headline, t => new RegExp(`minus #${k}\\b`).test(t));
    return hit;
  });
  await check('ensemble: a pinned member stays in the comparison', async () => {
    await page.click(sel('condition-9'));
    await waitText(page, headline, t => /minus #9\b/.test(t));
    await page.click(sel('member-pin-9'));
    await page.waitForSelector(sel('item-pin-9'));
    await openSettings(page, 3);
    // the settings were rebuilt with the new choice
    await page.waitForFunction(s => document.querySelector(s).options.length === 2, sel('plot-with-3'), { timeout: 10000 });
    await selectIndex(page, 'plot-with-3', 1);
    await page.click(sel('condition-2'));
    const h = await waitText(page, headline, t => /#9 minus #2\b/.test(t));
    await page.click(sel('item-remove-pin-9'));
    await page.waitForSelector(sel('item-pin-9'), { state: 'detached' });
    await page.waitForFunction(s => document.querySelector(s).options.length === 1, sel('plot-with-3'), { timeout: 10000 });
    return h;
  });
  await check('ensemble: expression metric (rejected without expression, then used)', async () => {
    await openSettings(page, 3);
    const labels = await optionLabels(page, 'plot-metric-3');
    const ei = labels.findIndex(l => /expression/i.test(l));
    const before = await page.$eval(sel('plot-metric-3'), e => e.selectedIndex);
    await selectIndex(page, 'plot-metric-3', ei);
    const msg = await waitText(page, 'plot-error-3', t => t.length > 0);
    await page.waitForFunction(([s, b]) => document.querySelector(s).selectedIndex === b, [sel('plot-metric-3'), before], { timeout: 10000 });
    await fill(page, 'expr', 'x * y');
    await page.click(sel('expr-eval'));
    await waitText(page, 'expr-status', t => /x \* y/.test(t));
    await selectIndex(page, 'plot-metric-3', ei);
    await waitText(page, headline, t => /Δ x \* y \(final value\)/.test(t));
    assert((await text(page, 'plot-error-3')) === '', 'unexpected plot error');
    await waitPlotsDrawn(page);
    return msg;
  });
  await check('ensemble: reduce at cursor follows the frame slider', async () => {
    const labels = await optionLabels(page, 'plot-reduce-3');
    await selectIndex(page, 'plot-reduce-3', labels.findIndex(l => /cursor/.test(l)));
    await page.waitForTimeout(500);
    const h0 = await text(page, headline);
    await setRange(page, 'frame', 30);
    const h1 = await waitText(page, headline, t => t !== h0);
    assert((await text(page, 'plot-error-3')) === '', 'plot error');
    return `${h0} -> ${h1}`;
  });
  await check('ensemble: theme toggle redraws every plot', async () => {
    const th = await rootAttr(page, 'data-theme');
    await page.click(sel('theme'));
    await waitAttr(page, '.si-root', 'data-theme', v => v !== th);
    await page.waitForTimeout(500);
    const n = await waitPlotsDrawn(page);
    const c = await themeContrasts(page);
    for (const [k, v] of Object.entries(c)) assert(v >= 4.5, `${k} contrast ${v.toFixed(2)}`);
    assertClean(page);
    return `${await rootAttr(page, 'data-theme')}: ${n} saturated pixels`;
  });
  await check('ensemble: export reproduces the selected member', async () => {
    await page.click(sel('condition-4'));
    await waitText(page, headline, t => /minus #4\b/.test(t));
    await page.click(sel('export'));
    const code = await waitText(page, 'export-code', t => /selected member: #4/.test(t));
    assert(/conditions = \[/.test(code) && /remake\(prob;/.test(code), code.slice(0, 300));
    await page.click(sel('export-patch'));
    return waitText(page, 'export-code', t => t.startsWith('p_patch'));
  });
  await check('ensemble: second tab keeps its own plots and selection', async () => {
    const [h1, k1] = [await text(page, headline), await plotKinds(page)];
    const p2 = await openPage(ctx, '/ensemble');
    await waitChromatic(p2);
    await p2.click(sel('condition-11'));
    await waitText(p2, 'selection', t => /member #11\b/.test(t));
    await p2.selectOption(sel('plot-type-1'), 'thumbnails');
    // it opened with the plots of tab 1 and goes its own way from there
    await waitKinds(p2, 'thumbnails,distribution,compare,timeseries');
    await page.waitForTimeout(500);
    assert((await text(page, headline)) === h1 && (await plotKinds(page)) === k1, 'tab 1 changed');
    assertClean(p2);
    await p2.close();
    return h1;
  });
  await check('ensemble: clearing the expression resets the metric dropdown', async () => {
    const labels = await optionLabels(page, 'plot-metric-3');
    const ei = labels.findIndex(l => /expression/i.test(l));
    assert((await page.$eval(sel('plot-metric-3'), e => e.selectedIndex)) === ei, 'metric is not the expression');
    await page.click(sel('expr-clear'));
    const msg = await waitText(page, 'plot-error-3', t => /metric reset/.test(t));
    await page.waitForFunction(([s, i]) => document.querySelector(s).selectedIndex !== i, [sel('plot-metric-3'), ei], { timeout: 10000 });
    const shown = await page.$eval(sel('plot-metric-3'), e => e.options[e.selectedIndex].text);
    assert(!/expression/i.test(shown), `dropdown still shows ${shown}`);
    return `${msg} | dropdown: ${shown}`;
  });
  await check('ensemble: reload, narrow viewport, zero errors', async () => {
    page.__problems.length = 0;
    await page.reload({ waitUntil: 'load' });
    await waitReady(page);
    await waitChromatic(page);
    await page.setViewportSize({ width: 390, height: 900 });
    await page.waitForTimeout(600);
    await assertNoOverflow(page);
    return assertClean(page);
  });
  await ctx.close();
}

if (wanted('ensemble-kinds')) {
  const ctx = await browser.newContext();
  const eachKind = async (page, kinds, rest) => {
    const out = [];
    for (const kind of kinds) {
      await page.selectOption(sel('plot-type-1'), kind);
      await waitKinds(page, [kind, ...rest].join());
      out.push(`${kind} ${await waitPlotsDrawn(page)}`);
      assert((await text(page, 'plot-error-1')) === '', await text(page, 'plot-error-1'));
    }
    return out.join('; ');
  };
  await check('ens-sde (light): replicates drawn as members, means or not at all; all plot types draw', async () => {
    const page = await openPage(ctx, '/ens-sde');
    assert((await rootAttr(page, 'data-theme')) === 'light', 'fixture should start light');
    await waitPlotsDrawn(page);
    const seen = [];
    for (let k = 0; k < 3; k++) {
      const m = await text(page, 'condition-mode-1');
      seen.push(m);
      await page.click(sel('condition-mode-1'));
      await waitText(page, 'condition-mode-1', t => t !== m);
    }
    assert(seen.join() === 'draw: members,draw: mean,draw: hidden', seen.join());
    const out = await eachKind(page, ['distribution', 'compare', 'thumbnails', 'map'], ['timeseries']);
    const d = await text(page, 'diagnostics');
    assert(/3 condition\(s\) × 4 member/.test(d), d);
    assertClean(page);
    return out;
  });
  await check('ens-large: 64 members open as condition means; the filter finds a member', async () => {
    const page = await openPage(ctx, '/ens-large');
    await waitPlotsDrawn(page);
    assert((await text(page, 'condition-mode-1')) === 'draw: mean', 'conditions are not aggregated');
    const count = n => page.waitForFunction(m => document.querySelectorAll('.si-condition').length === m, n, { timeout: 10000 });
    await count(16);
    await fill(page, 'items-filter', '#7');
    await count(1);
    await page.click(sel('member-7'));
    const t = await waitText(page, 'selection', s => /member #7\b/.test(s));
    await fill(page, 'items-filter', 'no such condition');
    await waitText(page, 'items', s => /nothing matches/.test(s));
    await fill(page, 'items-filter', '');
    await count(16);
    assertClean(page);
    await page.close();
    return t.split('\n')[0];
  });
  await check('ens-field: field compare and thumbnails draw', async () => {
    const page = await openPage(ctx, '/ens-field');
    const out = await eachKind(page, ['compare', 'thumbnails', 'distribution', 'map'], ['timeseries']);
    await setRange(page, 'frame', 5);
    await page.waitForTimeout(500);
    assert((await text(page, 'plot-error-1')) === '', 'plot error');
    assertClean(page);
    return out;
  });
  await check('ens-summary: no time axis, one plot fills the figure', async () => {
    const page = await openPage(ctx, '/ens-summary');
    assert((await page.$(sel('frame'))) === null, 'frame slider should be hidden');
    assert((await page.$(sel('plot-reduce-1'))) === null, 'reduce should be hidden');
    assert((await attrOf(page, 'plot-add-timeseries', 'aria-disabled')) === 'true', 'a time plot is offered');
    const [b] = await plotBoxes(page);
    assert(b.h > 0.9 * b.H, `plot height ${b.h} of ${b.H}`);
    const out = await eachKind(page, ['compare', 'distribution', 'map'], []);
    const d = await text(page, 'diagnostics');
    assert(/prob_func/.test(d), 'reconstruction note missing');
    assertClean(page);
    return out;
  });
  await ctx.close();
}

// ---------------------------------------------------------------------------------------
// /mtk: ModelingToolkit system (live) with subsystems, descriptions, and a fixed parameter

if (wanted('mtk')) {
  const ctx = await browser.newContext();
  let page;
  await check('mtk: model equations and observed equations listed', async () => {
    page = await openPage(ctx, '/mtk');
    const eqs = await page.$eval(sel('model-equations'), el => el.textContent);
    assert(/dw\/dt ~/.test(eqs), `no dw/dt: ${eqs}`);
    assert(/\(observed\)/.test(eqs), 'observed equation missing');
    assert(!/Differential|\(t\)/.test(eqs), `unprettified: ${eqs}`);
    return eqs.split('\n').length + ' equations';
  });
  await check('mtk: parameters grouped by subsystem, fixed parameter not steerable', async () => {
    const groups = await page.$$eval('[data-si-group]', els => els.map(e => e.getAttribute('data-si-group')));
    assert(groups.includes('a') && groups.includes('b'), `groups: ${groups}`);
    const params = await page.$$eval('.si-param', els => els.map(e => e.getAttribute('data-si-param')));
    assert(!params.includes('c'), 'fixed parameter c has a slider');
    assert(params.includes('g') && params.includes('a₊k'), `params: ${params}`);
    const fixed = await text(page, 'params-fixed');
    assert(/c = 1/.test(fixed), fixed);
    const tip = await page.$eval('.si-param[data-si-param="g"] [title]', el => el.getAttribute('title'));
    assert(/coupling gain/.test(tip), `tooltip: ${tip}`);
    return `${params.join(' ')} | fixed: ${fixed}`;
  });
  await check('mtk: a click tool says why it does not apply, until the view allows it', async () => {
    await selectIndex(page, 'tool-1', 1);
    const why = await waitText(page, 'tool-note-1', t => /needs a 2D projection/.test(t));
    const labels = await optionLabels(page, 'plot-axes-1');
    const from = await page.$eval(sel('plot-axes-1'), e => e.selectedIndex);
    await selectIndex(page, 'plot-axes-1', labels.findIndex(l => !/3D/.test(l) && !/s/.test(l)));
    await waitText(page, 'tool-note-1', t => t === '', 30000);
    await selectIndex(page, 'plot-axes-1', from);
    await waitText(page, 'tool-note-1', t => t === why, 30000);
    await selectIndex(page, 'tool-1', 0);
    await waitText(page, 'tool-note-1', t => t === '');
    return why;
  });
  await check('mtk: steering a namespaced parameter exports a symbolic map', async () => {
    await fill(page, 'param-input-a₊k', '0.8');
    await page.waitForTimeout(400);
    await page.click(sel('step'));
    await page.waitForTimeout(300);
    await page.click(sel('export'));
    const code = await waitText(page, 'export-code', t => /sys\.a\.k/.test(t));
    assert(/sys\.a\.k => 0\.8/.test(code), 'symbolic patch missing');
    assert(/bound to `sys`/.test(code), 'sys note missing');
    return code.split('\n').find(l => l.startsWith('p_patch'));
  });
  await check('mtk: no overflow, zero errors', async () => {
    // a few more steps so the live trajectory is long enough to measure
    await fill(page, 'stride', '5');
    for (let k = 0; k < 6; k++) await page.click(sel('step'));
    await waitChromatic(page, MAIN_REGION, 40);
    await assertNoOverflow(page);
    return assertClean(page);
  });
  await ctx.close();
}

// ---------------------------------------------------------------------------------------
// Host notebooks: bound live parameters, Slate palette theme, views in a cell, snapshots

if (wanted('host')) {
  const ctx = await browser.newContext();
  let page;
  await check('bound: host control value applied and badge shown', async () => {
    page = await openPage(ctx, '/bound');
    const badge = await page.$eval('.si-param[data-si-param="a"]', el => el.getAttribute('data-si-bound'));
    assert(badge === 'a', `bound attr ${badge}`);
    const t = await page.$eval('.si-param[data-si-param="a"]', el => el.innerText);
    assert(/⇄ a/.test(t), t);
    const v = await page.$eval(sel('param-input-a'), el => Number(el.value));
    assert(v === 2, `initial bound value ${v}`);
    return `a = ${v}`;
  });
  await check('bound: slider edit writes back; host-side change moves the slider', async () => {
    await fill(page, 'param-input-a', '0.9');
    await page.waitForTimeout(400);
    await page.click(sel('export-patch'));
    let patch = await waitText(page, 'export-code', t => /\b0\.9\b/.test(t));
    // the simulated notebook clamps 0.77 to 1.11; the inspector follows the host
    await fill(page, 'param-input-a', '0.77');
    await page.waitForFunction(s => Math.abs(Number(document.querySelector(s).value) - 1.11) < 1e-9,
      sel('param-input-a'), { timeout: 10000 });
    await page.click(sel('export-patch'));
    patch = await waitText(page, 'export-code', t => /1\.11/.test(t));
    assertClean(page);
    return patch;
  });
  await check('bound-domain: slider mirrors the control; out-of-domain values are not written back', async () => {
    const p = await openPage(ctx, '/bound-domain');
    const stops = await p.$eval(sel('param-a'), el => Number(el.max) - Number(el.min) + 1);
    assert(stops === 51, `slider stops ${stops}`);
    await fill(p, 'param-input-a', '4.725');
    const note = await waitText(p, 'param-bind-note-a', t => /0\.5:0\.05:3\.0/.test(t));
    await p.click(sel('export-patch'));
    await waitText(p, 'export-code', t => /\ba = 4\.725\b/.test(t));   // the model takes it
    await fill(p, 'param-input-a', '1.25');
    await waitText(p, 'param-bind-note-a', t => t === '');
    assertClean(p);
    return note;
  });
  await check('nord: Slate palette theme, AA contrast, toggle returns to nord', async () => {
    const p = await openPage(ctx, '/nord');
    const out = [];
    for (const expect of ['nord', 'light', 'nord']) {
      const th = await rootAttr(p, 'data-theme');
      assert(th === expect, `theme ${th}, expected ${expect}`);
      const c = await themeContrasts(p);
      for (const [k, v] of Object.entries(c)) assert(v >= 4.5, `${th} ${k} contrast ${v.toFixed(2)}`);
      out.push(`${th}: muted ${c.muted.toFixed(1)}`);
      if (expect !== 'nord' || out.length === 1) {
        await p.click(sel('theme'));
        await waitAttr(p, '.si-root', 'data-theme', v => v !== th);
        await p.waitForTimeout(300);
      }
    }
    await waitChromatic(p);
    assertClean(p);
    await p.close();
    return out.join(' ; ');
  });
  // a page like a KaimonSlate notebook: the cell's output is replaced when the cell runs again
  const inCell = async p => {
    const h = await p.waitForSelector('#cell-view iframe', { timeout: 30000 });
    const f = await h.contentFrame();
    await f.waitForSelector('.si-root', { timeout: 60000 });
    return f;
  };
  const colored = f => f.evaluate(() => {
    const cv = document.querySelector('[data-si-role="canvas"] canvas');
    if (!cv || !cv.width) return 0;
    const c = document.createElement('canvas'); c.width = cv.width; c.height = cv.height;
    const g = c.getContext('2d'); g.drawImage(cv, 0, 0);
    const d = g.getImageData(0, 0, c.width, c.height).data;
    let n = 0;
    for (let i = 0; i < d.length; i += 16) if (Math.max(d[i], d[i + 1], d[i + 2]) - Math.min(d[i], d[i + 1], d[i + 2]) > 45) n++;
    return n;
  }).catch(() => 0);
  // the cell shows run `run` with a = `a`, drawn
  const shows = async (p, a, ms = 45000) => {
    const t = Date.now();
    let last = '';
    while (Date.now() - t < ms) {
      try {
        const f = await inCell(p), n = await colored(f);
        last = `${await f.$eval(sel('param-input-a'), e => `a = ${Number(e.value).toFixed(1)}`)} | ${n} colored`;
        if (n > 200 && new RegExp(`\\ba = ${a}\\b`).test(last)) return f;
      } catch (e) { last = e.message.slice(0, 100); }             // the frame was replaced meanwhile
      await p.waitForTimeout(150);
    }
    throw new Error(`a = ${a} not drawn: ${last}`);
  };
  const kinds = f => f.$$eval('[data-si-role="plots"] > [data-kind]', es => es.map(e => e.dataset.kind).join());
  let nb;
  await check('cell: a view is drawn again each time its cell runs, and keeps its plots', async () => {
    nb = await openPage(ctx, '/notebook', { view: false });
    let f = await shows(nb, '1.5');
    await f.click(sel('plot-add-phase'));
    await f.waitForFunction(() => document.querySelectorAll('[data-si-role="plots"] > [data-kind]').length === 3, null, { timeout: 60000 });
    const out = [];
    for (const a of ['1.0', '2.5', '1.5']) {                       // the third run repeats the first
      await nb.click('#run button');
      f = await shows(nb, a);
      assert((await kinds(f)) === 'phase,phase,timeseries', `plots after a = ${a}: ${await kinds(f)}`);
      out.push(a);
    }
    // the frame is as high as the view, without scroll bars
    const [frame, root] = [await nb.$eval('#cell-view iframe', e => e.clientHeight), await f.$eval('.si-root', e => e.getBoundingClientRect().height)];
    assert(Math.abs(frame - root) <= 1, `frame ${frame} px, view ${root} px`);
    assertClean(nb);
    return `a = ${out.join(', ')} | ${frame} px`;
  });
  await check('cell: a reload and a second tab are drawn, and both tabs follow the cell', async () => {
    await nb.reload();
    await shows(nb, '1.5');
    const two = await openPage(ctx, '/notebook', { view: false });
    await shows(two, '1.5');
    await shows(nb, '1.5', 2000);
    await two.click('#run button');                                 // 5th run: a = 1.5 again
    await two.click('#run button');                                 // at once: a = 1.0
    await shows(two, '1.0'); await shows(nb, '1.0');
    assert((await kinds(await inCell(nb))) === 'phase,phase,timeseries', 'arrangement lost');
    assert(await nb.$eval('[data-si-role="cell-view-note"]', e => e.hidden), 'note shown although the view answered');
    assertClean(two); await two.close();
    return 'ok';
  });
  await check('cell: the host gets a picture of the plots with legends, also after a change', async () => {
    const f = await inCell(nb);
    await nb.waitForFunction(() => window.__slateSnapshot.view() !== '', null, { timeout: 30000 });
    await nb.waitForTimeout(2500);
    const before = await nb.evaluate(() => window.__slateSnapshot.view());
    assert(typeof before === 'string' && before.length > 10000, `picture: ${typeof before} ${before.length}`);
    // where the legend is in the page there must be its color in the picture
    const spot = await f.evaluate(() => {
      const cv = document.querySelector('.si-root canvas'), box = cv.getBoundingClientRect(), w = document.querySelector('.si-plot-legend .si-swatch');
      const r = w.getBoundingClientRect(), k = cv.width / box.width;
      return { x: (r.x + r.width / 2 - box.x) * k, y: (r.y + r.height / 2 - box.y) * k, color: getComputedStyle(w).backgroundColor };
    });
    const got = await nb.evaluate(async ({ x, y }) => {
      const img = new Image();
      await new Promise((ok, bad) => { img.onload = ok; img.onerror = bad; img.src = 'data:image/png;base64,' + window.__slateSnapshot.view(); });
      const c = document.createElement('canvas'); c.width = img.width; c.height = img.height;
      const g = c.getContext('2d'); g.drawImage(img, 0, 0);
      const d = g.getImageData(x, y, 1, 1).data;
      return `rgb(${d[0]}, ${d[1]}, ${d[2]})`;
    }, spot);
    assert(got === spot.color, `legend color ${got}, expected ${spot.color}`);
    await f.$eval(sel('frame'), e => { e.value = '12'; e.dispatchEvent(new Event('input', { bubbles: true })); });
    await nb.waitForFunction(b => window.__slateSnapshot.view() !== b, before, { timeout: 10000 });
    assertClean(nb);
    return `${before.length} chars`;
  });
  await check('cell: a live run keeps its pace while the view is scrolled out of sight', async () => {
    const p = await openPage(ctx, '/notebook-live', { view: false });
    const to = c => p.evaluate(s => document.querySelector(s).scrollIntoView({ behavior: 'instant', block: 'start' }), c);
    await to('#cell-view');
    const f = await inCell(p);
    await f.waitForSelector(sel('canvas') + ' canvas', { timeout: 60000 });
    const tick = () => f.$eval(sel('status'), e => Number(e.dataset.siTick));
    const rate = async ms => { const a = await tick(), t = Date.now(); await p.waitForTimeout(ms); return (await tick() - a) / (Date.now() - t) * 1000; };
    await f.click(sel('play'));
    const t = Date.now();
    while ((await tick()) < 20 && Date.now() - t < 60000) await p.waitForTimeout(200);     // compiled
    const near = await rate(3000);
    await to('#run');
    await p.waitForTimeout(700);
    const away = await rate(3000);
    await to('#cell-view');
    await f.click(sel('play'));
    assert(near > 4 && away > near / 2, `${near.toFixed(1)} updates/s in sight, ${away.toFixed(1)} out of sight`);
    assertClean(p); await p.close();
    return `${near.toFixed(1)} updates/s in sight, ${away.toFixed(1)} out of sight`;
  });
  await check('cell: an unreachable page is explained in the notebook', async () => {
    const p = await ctx.newPage();
    await p.route(/sciml-inspector/, r => r.abort());
    await p.goto(base + '/notebook');
    await p.waitForSelector('[data-si-role="cell-view-note"]', { state: 'visible', timeout: 20000 });
    const t = await p.$eval('[data-si-role="cell-view-note"]', e => e.innerText);
    assert(/did not answer/.test(t) && /forward that port/.test(t), t);
    await p.close(); await nb.close();
    return t.slice(0, 60);
  });
  await ctx.close();
}

// ---------------------------------------------------------------------------------------
// /embed, /book: views in a page of someone else

if (wanted('embed')) {
  const ctx = await browser.newContext();
  const drawn = (p, at) => p.waitForFunction(q => {
    const cv = document.querySelector(`${q} [data-si-role="canvas"] canvas`);
    if (!cv || !cv.width) return false;
    const c = document.createElement('canvas'); c.width = 200; c.height = 200;
    const g = c.getContext('2d'); g.drawImage(cv, 0, 0, 200, 200);
    const d = g.getImageData(0, 0, 200, 200).data;
    let n = 0;
    for (let i = 0; i < d.length; i += 4) if (Math.max(d[i], d[i + 1], d[i + 2]) - Math.min(d[i], d[i + 1], d[i + 2]) > 45) n++;
    return n > 20;
  }, at, { timeout: 60000 });
  const tick = (p, at) => p.$eval(`${at} ${sel('status')}`, e => Number(e.dataset.siTick));
  const advances = async (p, at) => { const a = await tick(p, at); await p.waitForTimeout(1500); return (await tick(p, at)) - a; };
  const states = async p => { await p.click('#states button'); await p.waitForTimeout(400); return p.$eval('#shown', e => e.innerText); };
  let p;
  await check('embed: two live views and text in one page are drawn and step on their own', async () => {
    p = await openPage(ctx, '/embed');
    await p.waitForSelector(`#two ${sel('canvas')} canvas`, { timeout: 60000 });
    for (const at of ['#one', '#two']) { await p.click(`${at} ${sel('step')}`); await drawn(p, at); }
    assert(/Text before/.test(await p.$eval('body', e => e.innerText)), 'text of the page is gone');
    const before = await tick(p, '#one');
    await p.click(`#two ${sel('step')}`);
    await p.waitForFunction(() => Number(document.querySelector('#two [data-si-role="status"]').dataset.siTick) >= 2);
    assert(await tick(p, '#one') === before, 'the first view stepped too');
    assertClean(p);
    return 'ok';
  });
  await check('embed: a slider of the page steers its view, and follows an edit in the view', async () => {
    const value = () => p.$eval(`#one ${sel('param-input-a')}`, e => Number(e.value));
    const thumb = () => p.$eval('#slider input', e => Number(e.value));
    assert(await value() === 1.5, `starts at ${await value()}`);
    await p.$eval('#slider input', e => { e.value = '9'; e.dispatchEvent(new Event('input', { bubbles: true })); });
    await p.waitForFunction(() => document.querySelector('#one [data-si-role="param-input-a"]').value === '2.5');
    await p.fill(`#one ${sel('param-input-a')}`, '1'); await p.press(`#one ${sel('param-input-a')}`, 'Enter');
    await p.waitForFunction(() => document.querySelector('#slider input').value === '3' && Number(document.querySelector('#slider-value').innerText) === 1);
    await p.fill(`#one ${sel('param-input-a')}`, '1.1'); await p.press(`#one ${sel('param-input-a')}`, 'Enter');
    await p.waitForFunction(() => /slider only takes/.test(document.querySelector('#one [data-si-role="param-bind-note-a"]').innerText));
    assert(await thumb() === 3 && await value() === 1.1, `thumb ${await thumb()}, view ${await value()}`);
    assertClean(p);
    return 'ok';
  });
  await check('embed: the focus returns to the Fork button of the same view', async () => {
    await p.click(`#two ${sel('fork-open')}`);
    await waitAttr(p, `#two ${sel('fork-panel')}`, 'data-open', v => v === '1');
    await p.waitForFunction(() => document.activeElement.closest('#two [data-si-role="fork-panel"]'));
    assert(await p.$eval(`#one ${sel('fork-panel')}`, e => e.dataset.open) === '0', 'the other dialog opened');
    await p.keyboard.press('Escape');
    await p.waitForFunction(() => document.activeElement.dataset.siRole === 'fork-open');
    assert(await p.evaluate(() => !!document.activeElement.closest('#two')), 'focus went to the other view');
    return 'ok';
  });
  await check('embed: a view out of sight keeps its pace, whichever it is', async () => {
    const out = [];
    for (const [at, away] of [['#two', '#slider'], ['#one', '#two']]) {
      await p.click(`${at} ${sel('play')}`);
      await waitAttr(p, `${at} ${sel('status')}`, 'data-state', v => v === 'running');
      const near = await advances(p, at);
      await p.evaluate(q => document.querySelector(q).scrollIntoView({ behavior: 'instant', block: 'start' }), away);
      await p.waitForTimeout(500);
      const far = await advances(p, at);
      assert(near > 4 && far > near / 2, `${at}: ${near} updates in sight, ${far} out of sight`);
      await p.click(`${at} ${sel('play')}`);
      out.push(`${at} ${near}/${far}`);
    }
    return out.join(' ');
  });
  await check('embed: a running view that is replaced ends, and the new one is drawn', async () => {
    await p.click(`#two ${sel('play')}`);
    await waitAttr(p, `#two ${sel('status')}`, 'data-state', v => v === 'running');
    assert(await states(p) === 'open', await states(p));
    await p.click('#again button');
    await p.waitForFunction(() => /again/.test(document.querySelector('#two [data-si-role="title"]')?.innerText), null, { timeout: 30000 });
    await p.click(`#two ${sel('step')}`);
    await drawn(p, '#two');
    let now = '';
    for (let i = 0; i < 20 && now !== 'closed ended, open'; i++) { now = await states(p); await p.waitForTimeout(200); }
    assert(now === 'closed ended, open', now);
    await p.click(`#one ${sel('step')}`);                          // the other view did not notice
    assertClean(p);
    return now;
  });
  await check('embed: a running view that is taken out of the page pauses', async () => {
    await p.click(`#two ${sel('play')}`);
    await waitAttr(p, `#two ${sel('status')}`, 'data-state', v => v === 'running');
    await p.evaluate(() => { window.kept = document.querySelector('#two .si-root'); window.kept.remove(); });
    await p.waitForFunction(() => window.kept.querySelector('[data-si-role="status"]').dataset.state === 'paused', null, { timeout: 10000 });
    await p.close();
    return 'ok';
  });
  await check('embed: in a book the view has the theme of the page and follows it', async () => {
    const out = [];
    const theme = at => p.$eval(`${at} .si-root`, e => e.dataset.theme);
    const becomes = (at, t) => waitAttr(p, `${at} .si-root`, 'data-theme', v => v === t, 30000);
    const q = await browser.newContext({ colorScheme: 'light' });
    p = await openPage(q, '/book');
    await becomes('#one', 'light');                                // the book's own preference said dark
    await p.emulateMedia({ colorScheme: 'dark' });
    await becomes('#one', 'dark');
    await p.evaluate(() => { document.documentElement.dataset.bonitobookTheme = 'light'; });
    await becomes('#one', 'light');
    const label = await p.$eval(`#one ${sel('theme')}`, e => e.innerText);
    assert(/Dark/.test(label), `button says ${label}`);
    await p.click(`#one ${sel('theme')}`);                         // the user decides until the page switches
    await becomes('#one', 'dark');
    await p.evaluate(() => { document.documentElement.dataset.bonitobookTheme = 'dark'; });
    await p.evaluate(() => { document.documentElement.dataset.bonitobookTheme = 'light'; });
    await becomes('#one', 'light');
    assert(await theme('#two') === 'dark', 'a theme given in the code changed');
    await drawn(p, '#one'); await drawn(p, '#two');
    assertClean(p); await q.close();
    return 'light, dark, light';
  });
  await ctx.close();
}

// ---------------------------------------------------------------------------------------
// /summary

if (wanted('summary')) {
  const ctx = await browser.newContext();
  await check('summary: loads cleanly', async () => {
    const page = await openPage(ctx, '/summary');
    assert((await rootAttr(page, 'data-si-adapter')) === 'SummaryRunAdapter', 'adapter attr');
    await assertNoOverflow(page);
    return assertClean(page);
  });
  await check('items: saved runs and ensembles are listed with their source and badge', async () => {
    const out = [];
    for (const [route, id, badge] of [['/plots', 'A', 'Unverified'], ['/ensemble', 'ens', 'Unverified'], ['/summary', 'A', 'Not reproducible']]) {
      const p = await openPage(ctx, route);
      const src = await text(p, `item-source-${id}`);
      const b = await text(p, `item-badge-${id}`);
      assert(src === 'from code' && b === badge, `${route}: ${src} / ${b}`);
      assert((await p.$$('[data-si-item-action^="steer"]')).length === 0, `${route}: steer buttons without a controller`);
      assertClean(p);
      await p.close();
      out.push(`${route} ${id}: ${b}`);
    }
    return out.join(', ');
  });
  await ctx.close();
}

// ---------------------------------------------------------------------------------------
// /plugin and /plugin-live: the cell model of test/plugin_fixture

// A point well inside a colored area of plot 1, in page coordinates: a cell of the lattice, once the picture
// has stopped changing.
async function cellPoint(page) {
  let last = '';
  for (let k = 0; k < 20; k++) {
    const p = await findCell(page);
    if (JSON.stringify(p) === last) return p;
    last = JSON.stringify(p);
    await page.waitForTimeout(500);
  }
  throw new Error('the lattice keeps changing');
}
async function findCell(page) {
  const b = (await plotBoxes(page))[0];
  await waitChromatic(page, [b.x / b.W, (b.y + 34) / b.H, (b.x + b.w) / b.W, (b.y + b.h) / b.H]);
  const p = await page.evaluate(([b, r]) => {
    const c = document.querySelector('.si-root [data-si-role="canvas"] canvas');
    const tmp = document.createElement('canvas');
    tmp.width = c.width; tmp.height = c.height;
    const g = tmp.getContext('2d');
    g.drawImage(c, 0, 0);
    const k = c.width / b.W, box = c.getBoundingClientRect();
    const at = (x, y) => [...g.getImageData(Math.round(x * k), Math.round(y * k), 1, 1).data];
    const colorful = d => Math.max(...d.slice(0, 3)) - Math.min(...d.slice(0, 3)) > 45;
    for (let y = b.y + 40; y < b.y + b.h - r; y += 5) {
      for (let x = b.x + r; x < b.x + b.w - r; x += 5) {
        const d = at(x, y);
        if (colorful(d) && [[r, 0], [-r, 0], [0, r], [0, -r]].every(([i, j]) => at(x + i, y + j).join() === d.join())) return { x: box.x + x, y: box.y + y };
      }
    }
    return null;
  }, [b, 8]);
  assert(p, 'no cell found in the lattice plot');
  return p;
}

if (wanted('plugin')) {
  const ctx = await browser.newContext();
  let page;
  await check('plugin: a run of another package opens with its own plot and a step clock', async () => {
    page = await openPage(ctx, '/plugin');
    assert((await plotKinds(page)) === 'lattice,timeseries', await plotKinds(page));
    assert((await optionLabels(page, 'plot-type-1')).join() === 'Cell lattice,Time series', 'plot menu');
    assert(/^MCS = 0/.test(await text(page, 'status-text')), 'clock');
    assert(/cells/.test(await text(page, 'diagnostics')), 'diagnostics');
    assert(/division volume = 14/.test(await text(page, 'params')), 'parameters');
    const n = await waitPlotsDrawn(page);
    await assertNoOverflow(page);
    assertClean(page);
    return n;
  });
  await check('plugin: a clicked cell is followed through time and into the time plot', async () => {
    const p = await cellPoint(page);
    await page.mouse.click(p.x, p.y);
    const s = await waitText(page, 'selection', t => /^A · cell [4-7] · 4 sites/.test(t), 8000);
    const id = s.match(/cell (\d)/)[1];
    await waitText(page, 'plot-legend-2', t => t.includes(`volume of cell ${id}`));
    const seen = [];
    for (const f of [15, 22, 41]) {
      await setRange(page, 'frame', f);
      await waitText(page, 'status-text', t => t.includes(`frame ${f}/`));
      seen.push(await attrOf(page, 'selection', 'data-status'));
    }
    assert(seen[0] === 'present' && seen[2] !== 'present', seen.join());
    assertClean(page);
    return `${s} -> ${seen.join(', ')}`;
  });
  await check('plugin: encodings with their legend, the other theme, and a second lattice from the menu', async () => {
    await setRange(page, 'frame', 20);
    assert(/13 sites or more/.test(await text(page, 'plot-legend-1')), 'legend of the volume');
    await selectIndex(page, 'plot-encoding-1', 1);
    await waitText(page, 'plot-legend-1', t => /founder/.test(t) && /daughter/.test(t));
    const th = await rootAttr(page, 'data-theme');
    await page.click(sel('theme'));
    await waitAttr(page, '.si-root', 'data-theme', v => v !== th);
    await page.click(sel('plot-add-lattice'));
    await waitKinds(page, 'lattice,lattice,timeseries');
    const n = await waitPlotsDrawn(page);
    await page.click(sel('export-workspace'));
    const code = await waitText(page, 'export-code', t => t.length > 0);
    assert(/LatticeSpec\(; encoding = :origin\)/.test(code) && /Reproduces it: Exact/.test(code), code.slice(-400));
    assertClean(page);
    await page.close();
    return n;
  });
  await check('plugin: live, its click tool removes a cell and the badge says what an export still covers', async () => {
    const p = await openPage(ctx, '/plugin-live');
    await fill(p, 'stride', 5);
    await p.click(sel('step'));
    await waitText(p, 'status-text', t => /frame 6\/6/.test(t));
    assert((await text(p, 'item-badge-A')) === 'Exact', 'badge before');
    assert((await optionLabels(p, 'tool-1')).join() === 'Inspect,Remove cell', 'tools');
    await selectIndex(p, 'tool-1', 1);
    const c = await cellPoint(p);
    await p.mouse.click(c.x, c.y);
    const msg = await waitText(p, 'live-message', t => /^Removed cell [4-7]$/.test(t), 8000);
    await waitText(p, 'item-badge-A', t => /^From t = 5/.test(t));
    await waitText(p, 'item-source-A', t => /removed cell/.test(t));
    assertClean(p);
    return `${msg}; ${await text(p, 'item-source-A')}`;
  });
  await check('plugin: live, a fork with another parameter', async () => {
    const p = await openPage(ctx, '/plugin-live');
    await fill(p, 'stride', 5);
    await p.click(sel('step'));
    await waitText(p, 'status-text', t => /frame 6\/6/.test(t));
    await p.click(sel('fork-open'));
    await waitAttr(p, sel('fork-panel'), 'data-open', v => v === '1');
    await fill(p, 'fork-param-divide', 9);
    await p.click(sel('fork-confirm'));
    const src = await waitText(p, 'item-source-B', t => /divide 14.0 → 9.0/.test(t));
    await p.click(sel('step'));
    await waitText(p, 'status-text', t => /frame 6\/6/.test(t));
    assertClean(p);
    await p.close();
    return src;
  });
  await ctx.close();
}

await browser.close();
const failed = results.filter(r => !r.ok);
console.log(JSON.stringify({ summary: true, total: results.length, failed: failed.length }));
if (outFile) writeFileSync(outFile, JSON.stringify(results, null, 1));
process.exit(failed.length ? 1 : 0);
