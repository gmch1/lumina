// Run with Node and playwright-core available. Set CHROMIUM_PATH for a system browser.
// All requests are intercepted, including the simulated failure after locking.
const assert = require('node:assert/strict');
const path = require('node:path');
const { chromium } = require('playwright-core');
const web = path.resolve(__dirname, '../../Sources/Lumina/Resources/Web');

async function check(browser, width) {
  const page = await browser.newPage({ viewport: { width, height: 800 } });
  const errors = [];
  page.on('pageerror', error => errors.push(error.message));
  page.setDefaultTimeout(5000);
  await page.addInitScript(() => sessionStorage.setItem('lumina.web.private.token', 'test-token'));
  const items = Array.from({ length: 1000 }, (_, i) => ({
    id: 'id' + i, title: 'Video ' + i, relativePath: 'Series/Ep' + i + '.mkv',
    sourceId: 'test', mediaKind: 'movie', year: 2026, videoCodec: 'HEVC', fingerprint: 'fp-' + i
  }));
  const library = {
    allItems: items, movieIds: items.map(item => item.id),
    sources: [{ id: 'test', name: 'SecretAlbum', kind: 'SMB', itemCount: items.length }],
    series: [], recentlyAddedIds: [], continueWatchingIds: []
  };
  let locked = false;
  const writes = [];
  await page.route('**/*', route => {
    const url = new URL(route.request().url()).pathname;
    if (url === '/api/private/lock') locked = true;
    if (url === '/api/private/status') return route.fulfill({json:{configured:true,unlocked:false}});
    if (url.endsWith('/watched')) {
      const id = url.split('/').at(-2);
      writes.push([id, route.request().postDataJSON().fingerprint]);
      items.find(item => item.id === id).isWatched = true;
    }
    if (url === '/api/library') return route.fulfill({ status: 503, json: {} });
    if (url === '/api/private/library') return route.fulfill({ json: library });
    if (url.startsWith('/api/')) return route.fulfill({ json: {} });
    const file = url === '/private' ? 'index.html' : path.basename(url);
    return ['index.html', 'app.js', 'app.css'].includes(file)
      ? route.fulfill({ path: path.join(web, file) }) : route.abort();
  });

  async function markWatched() {
    const refreshed = page.waitForResponse(r => r.url().endsWith('/api/private/library'));
    await page.evaluate(() => {
      const button = [...document.querySelectorAll('[data-more-id]')].find(el => {
        const r = el.getBoundingClientRect();
        return r.x > 0 && r.x < innerWidth && r.y > 110 && r.y < innerHeight - 150;
      });
      button.click();
    });
    await page.locator('#cmToggleWatchedBtn').click();
    await refreshed;
    const [id] = writes.at(-1);
    await page.locator(`[data-play-id="${id}"] .watched-badge`).first().waitFor({state:'attached'});
  }

  await page.goto('http://localhost/private');
  const shelf = page.locator('.windowed').first();
  await shelf.evaluate(el => { el.scrollLeft = 15000; });
  await page.waitForFunction(() => !document.querySelector('[data-play-id="id0"]'));
  await markWatched();
  assert.equal(await shelf.evaluate(el => el.scrollLeft), 15000);
  await page.locator('[data-open-source]').first().click();
  await page.waitForSelector('.grid .card');
  await page.locator('#content').evaluate(el => { el.scrollTop = 24000; });
  await page.waitForFunction(() => !document.querySelector('[data-play-id="id0"]'));
  await markWatched();
  const scroll = await page.locator('#content').evaluate(el => el.scrollTop);
  assert(Math.abs(scroll - 24000) <= 1, 'scroll position changed to ' + scroll);
  assert(await page.locator('.grid .card').count() < 100);
  if (width === 1360) {
    await page.evaluate(()=>window.dispatchEvent(new Event('focus')));
  }
  else await page.evaluate(() => {
    // The inactivity period has elapsed, but the periodic check hasn't run yet.
    const now = Date.now();
    Date.now = () => now + 301000;
    document.querySelector('[data-play-id]').dispatchEvent(new PointerEvent('pointerdown', { bubbles: true }));
  });
  await page.waitForSelector('#retryLoadAllBtn');
  assert(locked);
  assert.equal(writes.length, 2);
  for (const [id, fp] of writes) assert.equal(fp, 'fp-' + id.slice(2));
  assert.equal(await page.locator('#pageTitle').innerText(), '首页');
  assert.equal(await page.evaluate(() => sessionStorage.getItem('lumina.web.private.token')), null);
  assert(!await page.evaluate(() => document.body.textContent.includes('SecretAlbum')));
  assert.deepEqual(errors, []);
  await page.close();
  console.log('Passed at width', width);
}

async function checkIdleDeadline(browser) {
  const page = await browser.newPage();
  page.setDefaultTimeout(5000);
  const start = Date.now();
  await page.clock.setFixedTime(start);
  await page.addInitScript(() => {
    if (!sessionStorage.initialized) {
      sessionStorage.initialized = '1';
      sessionStorage.setItem('lumina.web.private.token', 'test-token');
      localStorage.setItem('lumina.privateIdle', '1');
    }
  });
  await page.route('**/*', route => {
    const url = new URL(route.request().url()).pathname;
    if (url.startsWith('/api/')) return route.fulfill({json:{unlocked:true}});
    return route.fulfill({path:path.join(web,url.startsWith('/assets/') ? path.basename(url) : 'index.html')});
  });
  await page.goto('http://localhost/private');
  await page.waitForSelector('#privateLockBtn');
  await page.clock.setFixedTime(start + 40000);
  await page.reload();
  await page.waitForSelector('#privateLockBtn');
  await page.clock.setFixedTime(start + 61000);
  await page.evaluate(() => window.dispatchEvent(new Event('focus')));
  await page.waitForSelector('#privateKeyBtn');
  assert.equal(await page.evaluate(() => sessionStorage.getItem('lumina.web.private.token')), null);
  await page.close();
  console.log('Passed private idle deadline across reload');
}

async function checkSpaceSwitch(browser) {
  const page = await browser.newPage();
  page.setDefaultTimeout(5000);
  const errors = [];
  page.on('pageerror', e => errors.push(e.message));
  const polls = { normal: 0, private: 0 };
  const pending = [];
  const photo = { id: 'photo', title: 'PrivatePhoto', sourceId: 'test', mediaKind: 'photo' };
  await page.route('**/*', async route => {
    const url = new URL(route.request().url()).pathname;
    if (!url.startsWith('/api/')) {
      const file = url === '/' ? 'index.html' : path.basename(url);
      return ['index.html', 'app.js', 'app.css'].includes(file)
        ? route.fulfill({ path: path.join(web, file) }) : route.abort();
    }
    if (url.endsWith('/console')) {
      const space = url.includes('/private/') ? 'private' : 'normal';
      polls[space]++;
      // Keep the normal queue idle after locking. A fresh active reply would
      // legitimately make the button busy before the isolation assertion.
      if (space === 'normal' && polls.private > 0)
        return route.fulfill({ json: { hasActiveTasks: false, tasks: [] } });
      return route.fulfill({ json: { hasActiveTasks: true, tasks: [{ isActive: true, shortLabel: space }] } });
    }
    if (url.endsWith('/sources')) {
      pending.push(route);
      return;
    }
    if (url === '/api/private/status') return route.fulfill({ json: { configured: true } });
    if (url === '/api/private/unlock') return route.fulfill({ json: { token: 'private' } });
    if (url === '/api/private/library') return route.fulfill({ json: { allItems: [photo], homeMediaIds: ['photo'] } });
    if (url.endsWith('/photo/photo')) return route.fulfill({ body: '<svg xmlns="http://www.w3.org/2000/svg"/>', contentType: 'image/svg+xml' });
    return route.fulfill({ json: {} });
  });
  await page.goto('http://localhost/');
  await page.waitForSelector('#consoleBtn.busy');
  await page.locator('#privateKeyBtn').click();
  await page.waitForSelector('#pinModal .pin-key:not([disabled])');
  await page.keyboard.type('1234');
  await page.waitForSelector('[data-play-id="photo"]');
  const prior = polls.normal;
  await page.waitForTimeout(1800);
  assert.equal(polls.normal, prior);
  assert(polls.private >= 2, 'Private console did not resume polling');
  await page.locator('[data-play-id="photo"]').click();
  await page.waitForSelector('#lightbox.open');
  await page.keyboard.press('Escape');
  await page.waitForSelector('#lightbox.open', { state: 'detached' });
  assert(await page.evaluate(() => document.getElementById('lightboxImg').onerror === null));

  async function submit() {
    await page.locator('#addSourceTopBtn').click();
    await page.locator('#asHost').fill('test');
    await page.locator('#asShare').fill('video');
    const request = page.waitForRequest(r => r.url().endsWith('/sources'));
    await page.locator('#asSubmitBtn').click();
    await request;
  }
  await submit();
  assert.equal(await page.locator('#consoleBtnLabel').textContent(), 'private');
  await page.keyboard.press('Control+Shift+L');
  await page.waitForSelector('#privateKeyBtn');
  assert(!await page.locator('#consoleBtn').evaluate(el => el.classList.contains('busy')));
  await submit();
  assert.equal(pending.length, 2);
  await pending[0].fulfill({ json: { name: 'Old space' } });
  await page.waitForTimeout(120);
  assert(await page.locator('#asSubmitBtn').isDisabled(), 'Old response re-enabled the new submit button');
  await pending[1].fulfill({ json: { name: 'Current' } });
  await page.waitForSelector('#addSourceModal.open', { state: 'detached' });
  assert.deepEqual(errors, []);
  await page.close();
  console.log('Passed console, lightbox and overlapping submit checks');
}

(async () => {
  const browser = await chromium.launch({ executablePath: process.env.CHROMIUM_PATH });
  try {
    for (const width of [390, 1360]) await check(browser, width);
    await checkSpaceSwitch(browser);
    await checkIdleDeadline(browser);
  } finally {
    await browser.close();
  }
})().catch(error => { console.error(error); process.exitCode = 1; });
