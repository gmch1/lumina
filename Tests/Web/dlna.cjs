// Same playwright-core / CHROMIUM_PATH setup as library.cjs. No actual LAN traffic.
const assert = require('node:assert/strict');
const path = require('node:path');
const { chromium } = require('playwright-core');
const web = path.resolve(__dirname, '../../Sources/Lumina/Resources/Web');

async function check(browser, width, privateSpace) {
  const page = await browser.newPage({ viewport: { width, height: 820 } });
  const errors = [], actions = [];
  let active = '', compatible = false, paused = false, heldRefresh = null, heldList = null, delayRefresh = false;
  page.on('pageerror', error => errors.push(error.message));
  page.setDefaultTimeout(4000);
  if (privateSpace) await page.addInitScript(() => sessionStorage.setItem('lumina.web.private.token', 'private'));
  const movie = { id: 'movie', sourceId: 'library', fingerprint: '1-2', title: '旅行', mediaKind: 'movie', duration: 600 };
  await page.route('**/*', route => {
    const url = new URL(route.request().url()).pathname;
    if (url === '/api/info') return route.fulfill({ json: { castEnabled: !privateSpace } });
    if (url.endsWith('/library')) {
      return route.fulfill({ json: { sources: [], allItems: [movie], movieIds: ['movie'] } });
    }
    if (url === '/api/cast') {
      if (route.request().method() === 'GET') { heldList = route; return; }
      const request = route.request().postDataJSON();
      if (delayRefresh && request.action === 'refresh') { heldRefresh = route; return; }
      actions.push(request);
      if (request.action === 'cast') { active = request.device; compatible = request.mode === 'compat'; paused = false; }
      if (request.action === 'pause') paused = true;
      if (request.action === 'play') paused = false;
      if (request.action === 'stop') { active = ''; paused = false; }
      return route.fulfill({ json: {
        devices: [{ id: 'device', name: '客厅电视 <4K>', address: '192.168.1.45' }],
        active, activeDeviceName: active ? '客厅电视 <4K>' : '', compatible, paused,
        title: active ? '旅行' : '', duration: 600, position: request.action === 'seek' ? request.seconds : 0,
        sources: ['library']
      } });
    }
    if (url.startsWith('/api/')) return route.fulfill({ json: {} });
    const file = url === '/' || url === '/private' ? 'index.html' : path.basename(url);
    return ['index.html','app.js','app.css'].includes(file) ? route.fulfill({ path: path.join(web, file) }) : route.abort();
  });
  await page.goto('http://localhost/' + (privateSpace ? 'private' : ''));
  await page.locator('[data-more-id="movie"]').evaluate(el => el.click());
  if (privateSpace) {
    assert(!await page.locator('#cmCastBtn').isVisible());
    assert(!await page.locator('#webCastPill').isVisible());
    assert.equal(actions.length, 0);
  } else {
    await page.locator('#cmCastBtn').click();
    const device = page.locator('#castDevices button');
    await device.waitFor();
    assert((await device.textContent()).includes('<4K>'));
    await device.click();
    await page.locator('#castControls').waitFor();
    assert(await page.locator('#webCastPill').isVisible());
    await page.locator('[data-transport=pause]').click();
    await page.locator('[data-transport=play]').click();
    await page.locator('#castSeek').fill('72');
    // Playwright fill on a range input already dispatches change.
    await page.locator('[data-transport=stop]').click();
    await page.locator('#castControls').waitFor({state:'hidden'});
    assert(!await page.locator('#webCastPill').isVisible());
    assert.deepEqual(actions.map(a => a.action), ['refresh','cast','pause','play','seek','stop']);
    assert.equal(actions[1].item, movie.id);
    assert.equal(actions[1].fingerprint, movie.fingerprint);
    assert.equal(actions[4].seconds, 72);
    await page.locator('#castMode').selectOption('compat');
    await device.click();
    await page.locator('#castControls').waitFor();
    assert(await page.locator('#castSeekRow').isVisible());
    assert(await page.locator('#castDialog').evaluate(el => el.scrollWidth <= el.clientWidth));
    delayRefresh = true;
    await page.locator('#castRefresh').click();
    await page.keyboard.press('Escape');
    await page.locator('#castDialog').waitFor({state:'hidden'});
    delayRefresh = false;
    await page.locator('[data-more-id="movie"]').evaluate(el => el.click());
    await page.locator('#cmCastBtn').click();
    await device.waitFor();
    assert(!await page.locator('#castRefresh').isDisabled());
    assert(!await page.locator('#castPlayPauseBtn').isDisabled());
    assert(heldRefresh);
    await heldRefresh.fulfill({json: {}});
    if (width === 1360) {
      const silent = page.waitForRequest(r => r.url().endsWith('/api/cast') && r.method() === 'GET');
      await silent;
      assert(!await page.locator('#castRefresh').isDisabled());
      assert.equal(await page.locator('#castMessage').textContent(), '');
      await heldList.fulfill({json: {devices: [], sources: ['library']}});
      await page.locator('#castClose').click();
    }
  }
  assert.deepEqual(errors, []);
  await page.close();
  console.log('Cast controls passed', width, privateSpace ? 'private' : 'normal');
}

(async () => {
  const browser = await chromium.launch({ executablePath: process.env.CHROMIUM_PATH });
  try {
    await check(browser, 390, false);
    await check(browser, 1360, false);
    await check(browser, 390, true);
  } finally { await browser.close(); }
})().catch(error => { console.error(error); process.exitCode = 1; });
