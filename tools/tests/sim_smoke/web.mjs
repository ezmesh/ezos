// Web simulator smoke test: loads the WebAssembly build in headless
// Chromium and fails unless the page reaches its running state and the
// canvas shows a frame that is not all black.
//
// Usage: node web.mjs URL [screenshot.png]
// Needs the `playwright` package, resolved from the current directory (run
// it from where `npm install playwright` put node_modules), and its
// Chromium (npx playwright install chromium). CHROME may point at another
// Chromium binary.
//
// Each run happens twice: once as usual and once with WebGL disabled,
// because browsers without WebGL (blocklisted GPU, no software fallback)
// are where the canvas used to stay black while the firmware kept running.
import { createRequire } from 'node:module';
import path from 'node:path';

const { chromium } = createRequire(path.join(process.cwd(), 'noop.js'))('playwright');

const url = process.argv[2];
const shot = process.argv[3];
if (!url) {
  console.error('usage: node web.mjs URL [screenshot.png]');
  process.exit(2);
}

// Share of canvas pixels that must be lit. The Desktop (clock, icons,
// hint bar) lights well over this; a black or nearly black canvas does not.
const MIN_LIT = 0.02;
const TIMEOUT_MS = 30000;

async function run(label, args) {
  const browser = await chromium.launch({ executablePath: process.env.CHROME || undefined, args });
  const page = await browser.newPage();
  const errors = [];
  page.on('pageerror', (e) => errors.push(e.message));
  page.on('console', (m) => { if (m.type() === 'error' && !/404/.test(m.text())) errors.push(m.text()); });
  await page.goto(url);
  // The shell replaces Emscripten's "Running..." with "Running. ..." once
  // IndexedDB has loaded and main() has started.
  await page.waitForFunction(() => /^Running\. /.test(document.getElementById('status').textContent),
                             null, { timeout: TIMEOUT_MS });
  let lit = 0;
  const deadline = Date.now() + TIMEOUT_MS;
  while (Date.now() < deadline) {
    lit = await page.evaluate(() => {
      const c = document.getElementById('canvas');
      const t = document.createElement('canvas');
      t.width = c.width; t.height = c.height;
      const g = t.getContext('2d');
      g.drawImage(c, 0, 0);
      const d = g.getImageData(0, 0, t.width, t.height).data;
      let n = 0;
      for (let i = 0; i < d.length; i += 4) if (d[i] + d[i + 1] + d[i + 2] > 60) n++;
      return n / (t.width * t.height);
    });
    if (lit >= MIN_LIT) break;
    await page.waitForTimeout(500);
  }
  if (shot) await page.locator('#screen').screenshot({ path: shot.replace(/\.png$/, '-' + label + '.png') });
  const status = await page.textContent('#status');
  await browser.close();
  const ok = lit >= MIN_LIT && errors.length === 0;
  console.log(`${ok ? 'ok  ' : 'FAIL'} ${label}: ${(lit * 100).toFixed(1)}% lit, status "${status}"`);
  for (const e of errors) console.log('     page error: ' + e);
  return ok;
}

let ok = true;
for (const [label, args] of [['webgl', []], ['no-webgl', ['--disable-3d-apis']]]) {
  try {
    ok = (await run(label, args)) && ok;
  } catch (e) {
    console.log(`FAIL ${label}: ${e.message.split('\n')[0]}`);
    ok = false;
  }
}
process.exit(ok ? 0 : 1);
