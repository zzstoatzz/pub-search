import assert from 'node:assert/strict';
const { chromium, webkit } = await import(process.env.PLAYWRIGHT_MODULE || 'playwright');

for (const engine of [webkit, chromium]) {
  const browser = await engine.launch();
  try {
    const page = await browser.newPage();
    const did = 'did:plc:abcdefghijklmnopqrstuvwx';
    const api = '**/api/api/labeler';
    await page.route(api, route => route.fulfill({
      json: { counts: { labeled: 1 }, authors: [{ state: 'labeled', did, site: `leaflet.pub/p/${did}` }] },
    }));
    await page.route('https://labels.test/*', route => {
      const name = new URL(route.request().url()).pathname.slice(1);
      return route.fulfill({ path: new URL('../../site/' + (name === 'labels' ? 'labels.html' : name), import.meta.url).pathname });
    });
    await page.goto('https://labels.test/labels.html');
    await page.locator('#list .site').waitFor({ timeout: 3000 });
    for (const width of [320, 390, 1280]) {
      await page.setViewportSize({ width, height: 844 });
      assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
    }
    await page.route(api, route => route.fulfill({ status: 429, json: { error: 'rate limited' } }), { times: 1 });
    await page.reload();
    await page.getByText('try again').waitFor();
    assert.equal(await page.locator('#pipeline').count(), 0);
    await page.getByText('try again').click();
    await page.locator("#list .site").waitFor({ timeout: 3000 });
    assert.equal(await page.locator('#st-labeled').innerText(), '1 active');
  } finally {
    await browser.close();
  }
}
