const { chromium } = require('playwright-core')
const assert = require('node:assert/strict')
const path = require('node:path')
const web = path.resolve(__dirname, '../../Sources/Lumina/Resources/Web')

async function run(browser) {
  const p = await browser.newPage({ viewport: { width: 1366, height: 820 } })
  p.setDefaultTimeout(5000)
  const errors = [],
    requests = []
  p.on('pageerror', (e) => errors.push(e.message))
  const film = {
    id: 'one',
    title: '旅程',
    sourceId: 's',
    mediaKind: 'movie',
    fingerprint: 'f',
    duration: 200,
  }
  const full = { sources: [{ id: 's', name: '客厅' }], allItems: [film], movieIds: ['one'], series: [] }
  const v1 = '"lib-v8-abc-1"',
    v2 = '"lib-v8-abc-2"'
  let step = 0
  await p.route('**/*', (r) => {
    const u = new URL(r.request().url()),
      url = u.pathname
    if (url === '/api/info') return r.fulfill({ json: { saved: { favorites: step ? ['one'] : [] } } })
    if (url === '/api/private/library') return r.fulfill({ json: { progressItems: [], series: [] } })
    if (url === '/api/library') {
      requests.push([u.search, r.request().headers()['if-none-match']])
      if (step === 1) return r.fulfill({ status: 304 })
      if (step === 2)
        return r.fulfill({
          headers: { etag: v2 },
          json: {
            progressItems: [{ ...film, isInProgress: true, playbackPosition: 60 }],
            series: [],
            continueWatchingIds: ['one'],
            heroId: 'one',
          },
        })
      if (step === 3 && u.search)
        return r.fulfill({
          headers: { etag: v2 },
          json: { progressItems: [{ ...film, fingerprint: 'other' }], series: [], continueWatchingIds: [] },
        })
      if (step === 4 && u.search)
        return r.fulfill({
          headers: { etag: v2 },
          json: {
            progressItems: [film],
            series: [{ id: 'show', episodeIds: ['missing'] }],
            continueWatchingIds: [],
          },
        })
      return r.fulfill({
        headers: { etag: v1 },
        json: step === 3 ? { ...full, allItems: [{ ...film, title: '替换影片' }] } : full,
      })
    }
    if (url.startsWith('/api/')) return r.fulfill({ json: {} })
    return r.fulfill({ path: path.join(web, url.startsWith('/assets/') ? path.basename(url) : 'index.html') })
  })
  await p.goto('http://localhost/')
  await p.waitForSelector('[data-section=movies]')
  for (const selector of ['[data-section=favorites]', '.resume-banner', '[data-shelf=movies] .card']) {
    step++
    await p.evaluate(() => window.dispatchEvent(new Event('online')))
    if (step === 3) await p.locator(selector).filter({ hasText: '替换影片' }).first().waitFor()
    else await p.waitForSelector(selector)
  }
  step = 4
  await p.evaluate(() => window.dispatchEvent(new Event('online')))
  await p.locator('[data-shelf=movies] .card').filter({ hasText: '旅程' }).first().waitFor()
  assert.deepEqual(requests, [
    ['', undefined],
    ['?delta=1', v1],
    ['?delta=1', v1],
    ['?delta=1', v2],
    ['', undefined],
    ['?delta=1', v1],
    ['', undefined],
  ])
  const beforePrivate = requests.length
  await p.evaluate(() => sessionStorage.setItem('lumina.web.private.token', 'test'))
  await p.goto('http://localhost/private')
  await p.waitForSelector('#retryLoadAllBtn')
  assert.equal(requests.length, beforePrivate, 'Invalid private response fetched public library')
  assert.deepEqual(errors, [])
  console.log('Library refresh passed: 304, saved lists, progress delta, mismatched file fallback')
}
;(async () => {
  const browser = await chromium.launch({ executablePath: process.env.CHROMIUM_PATH })
  try {
    await run(browser)
  } finally {
    await browser.close()
  }
})().catch((e) => {
  console.error(e)
  process.exitCode = 1
})
