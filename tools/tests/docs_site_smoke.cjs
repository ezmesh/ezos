// Run against docs/ served at the origin root. Requires Playwright (not bundled).
// NODE_PATH=/tmp/ezos-browser/node_modules node tools/tests/docs_site_smoke.cjs
const { chromium } = require('playwright');
const assert = require('node:assert/strict');
(async () => {
  const base = process.env.DOCS_URL || 'http://127.0.0.1:8873';
  const browser = await chromium.launch({ executablePath: '/usr/bin/chromium', headless: true });
  try {
    const page = await browser.newPage({ viewport: { width: 1440, height: 1000 } });
    const errors = [];
    const requests = [];
    page.on('pageerror', error => errors.push(error.message));
    page.on('response', response => { if (response.status() >= 400) errors.push(`${response.status()}: ${response.url()}`); });
    page.on('request', request => requests.push(request.url()));
    await page.goto(base);
    await page.locator('.search:not([hidden])').waitFor();
    assert.equal(await page.locator('h1').innerText(), 'Take your world\noff-grid.');
    assert.equal(await page.locator('.cards .card').count(), 6);
    await page.keyboard.press('Tab');
    assert.equal(await page.locator(':focus').innerText(), 'Skip to content');
    await page.keyboard.press('Enter');
    assert.equal(await page.locator(':focus').getAttribute('id'), 'main-content');
    await page.screenshot({ path: '/tmp/ezos-home.png', fullPage: true });
    await page.locator('#docs-search').fill('draw_text');
    await page.waitForFunction(() => /results/.test(document.querySelector('#search-status').textContent));
    assert.ok(await page.locator('#search-results').innerText().then(text => text.includes('ez.display')));
    await page.locator('#search-results a').filter({ hasText: /^ez.display$/ }).click();
    assert.ok(page.url().endsWith('/api/display/index.html'));
    await page.locator('.toc a[href="#draw_text"]').click();
    await page.waitForFunction(() => document.querySelector('.toc a[href="#draw_text"]').getAttribute('aria-current') === 'location');
    assert.equal(await page.locator('nav [aria-current="page"]').innerText(), 'ez.display');
    await page.goto(base + '/manual/settings.html');
    assert.ok(await page.locator('main ul ul').count() > 0);
    await page.screenshot({ path: '/tmp/ezos-manual.png', fullPage: false });
    for (const [hash, heading, content] of [
      ['#add/v1?k=' + 'a'.repeat(64) + '&n=Ada%20Lovelace', 'Contact', 'Ada Lovelace'],
      ['#join/v1?t=private-token-never-transmit', 'Channel invite', 'encrypted'],
      ['#gps/v1?t=private-location-never-transmit', 'Location', 'encrypted'],
      ['#cal/v1?ts=1800000000&dur=3600&n=Field%20day&lat=52000000&lon=5000000', 'Calendar event', '60 minutes'],
      ['#gps/v1?lat=52000000&lon=5000000&n=Camp', 'Location', '52, 5'],
      ['#sigt/v1?k=P&n=abc123', 'Signal test', 'Probe'],
      ['#rxn/v1?h=abcdef01&e=2', 'Reaction', 'abcdef01'],
      ['#time/v1?t=1800000000', 'Time share', 'UTC'],
      ['#ack/v1?t=AQIDBAI', 'Delivery / read receipt', 'Read'],
      ['#cal/v9?n=Unsupported', 'Calendar event', 'not supported'],
      ['#new/v1?t=opaque', 'Device share', 'not supported'],
      ['#constructor/v1?t=opaque', 'Device share', 'not supported'],
      ['#add/v1?n=%GG', 'Contact', 'malformed'],
      ['#add/v1?k=' + 'a'.repeat(64) + '&n=%3Cimg%20src%3Dx%20onerror%3Dalert(1)%3E', 'Contact', '<img src=x onerror=alert(1)>'],
    ]) {
      await page.goto(base + '/' + hash);
      assert.equal(await page.locator('#share-title').innerText(), heading);
      assert.ok((await page.locator('#share-panel').innerText()).includes(content));
      assert.equal(await page.locator('#share-fields img').count(), 0);
      assert.ok(!(await page.locator('#share-panel').innerText()).includes('never-transmit'));
    }
    await page.evaluate(() => { location.hash = '#explore'; });
    await page.waitForFunction(() => document.querySelector('#share-panel').hidden);
    // Search requests on share URLs must not carry the fragment in URLs or referrers.
    await page.goto(base + '/#join/v1?t=private-token-never-transmit');
    await page.locator('#docs-search').fill('map');
    await page.waitForFunction(() => /results/.test(document.querySelector('#search-status').textContent));
    assert.ok(requests.every(url => !url.includes('never-transmit')));
    assert.ok(requests.every(url => url.startsWith(base)));
    await page.setViewportSize({ width: 390, height: 844 });
    await page.goto(base + '/');
    assert.equal(await page.locator('#side-body').isVisible(), false);
    await page.locator('.menu-toggle').click();
    assert.equal(await page.locator('.menu-toggle').getAttribute('aria-expanded'), 'true');
    await page.keyboard.press('Escape');
    assert.equal(await page.locator('.menu-toggle').getAttribute('aria-expanded'), 'false');
    await page.screenshot({ path: '/tmp/ezos-mobile.png', fullPage: true });
    for (const path of ['/', '/manual/settings/index.html', '/manual/sharing.html', '/api/display/', '/meshcore-protocol.html']) {
      await page.goto(base + path);
      assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), 'No horizontal page overflow: ' + path);
    }
    const noJS = await browser.newContext({ javaScriptEnabled: false, viewport: { width: 390, height: 844 } });
    const fallback = await noJS.newPage();
    await fallback.goto(base + '/manual/getting-started.html');
    assert.equal(await fallback.locator('#side-body').isVisible(), true);
    assert.ok(await fallback.locator('nav [aria-current="page"]').isVisible());
    for (const scheme of ['dark', 'light']) {
      await fallback.emulateMedia({ colorScheme: scheme });
      await fallback.goto(base + '/api/services/contacts/');
      assert.ok(await fallback.locator('.codehilite .kd').count() > 0);
      assert.equal(await fallback.locator('nav [aria-current="page"]').innerText(), 'services.contacts');
      assert.equal(await fallback.locator('nav [aria-current="page"]').evaluate(el =>
        el.closest('.nav-group').querySelector('summary').textContent), 'Lua services');
      const colors = await fallback.locator('.codehilite .kd').first().evaluate(el => ({
        token: getComputedStyle(el).color,
        body: getComputedStyle(document.body).color,
        scheme: getComputedStyle(document.documentElement).colorScheme,
      }));
      assert.notEqual(colors.token, colors.body);
      assert.equal(colors.scheme, scheme);
      assert.ok(await fallback.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
      await fallback.screenshot({path: '/tmp/ezos-api-' + scheme + '.png', fullPage: false});
    }
    assert.deepEqual(errors, []);
    console.log('Passed: desktop/mobile layout, keyboard focus, search, TOC, 14 share cases, fragment privacy, no-JS navigation, Lua API grouping and dark/light syntax highlighting.');
  } finally { await browser.close(); }
})().catch(error => { console.error(error); process.exitCode = 1; });
