const assert = require('node:assert/strict')
const path = require('node:path')
const { chromium } = require('playwright-core')
const root = path.resolve(__dirname, '../../Sources/Lumina/Resources/Web')

async function checkPreviews(browser) {
  const page = await browser.newPage({ viewport: { width: 1280, height: 810 } })
  page.setDefaultTimeout(5000)
  const video = require('node:fs').readFileSync(
    path.resolve(__dirname, '../../android/app/src/androidTest/assets/test.mp4'),
  )
  await page.addInitScript(() => {
    const create = URL.createObjectURL.bind(URL),
      revoke = URL.revokeObjectURL.bind(URL)
    window.previews = { created: 0, live: new Set() }
    URL.createObjectURL = (blob) => {
      const url = create(blob)
      if (blob.size > 2 * 1024 * 1024) {
        window.previews.live.add(url)
        window.previews.created++
      }
      return url
    }
    URL.revokeObjectURL = (url) => {
      window.previews.live.delete(url)
      revoke(url)
    }
  })
  const large =
    '<svg xmlns="http://www.w3.org/2000/svg" width="4" height="4"></svg>' + ' '.repeat(3 * 1024 * 1024)
  await page.route('**/*', (r) => {
    const pathName = new URL(r.request().url()).pathname
    if (pathName === '/api/library')
      return r.fulfill({
        json: {
          allItems: [
            {
              id: 'clip',
              title: '测试',
              sourceId: 's',
              duration: 120,
              mediaKind: 'movie',
              directPlayable: true,
            },
          ],
        },
      })
    if (pathName.startsWith('/api/preview/')) return r.fulfill({ contentType: 'image/svg+xml', body: large })
    if (pathName.endsWith('.mp4')) return r.fulfill({ contentType: 'video/mp4', body: video })
    if (pathName.startsWith('/api/')) return r.fulfill({ json: {} })
    return r.fulfill({
      path: path.join(root, pathName.startsWith('/assets/') ? path.basename(pathName) : 'index.html'),
    })
  })
  await page.goto('http://localhost/watch/clip')
  await page.waitForFunction(() => document.querySelector('video')?.currentTime > 0)
  await page.locator('video').evaluate((v) => v.pause())
  for (let i = 1; i <= 3; i++) {
    await page.locator('#seekbarWrap').hover({ position: { x: i * 130, y: 5 } })
    await page.waitForFunction((i) => window.previews.created === i, i)
    await page.waitForSelector('#seekbarPreviewImg.loaded')
  }
  assert.equal(await page.evaluate(() => window.previews.live.size), 2)
  await page.click('#closePlayerBtn')
  await page.waitForFunction(() => !window.previews.live.size)
  await page.close()
  console.log('Preview budget and cleanup passed')
}
async function check(browser, width) {
  const page = await browser.newPage({ viewport: { width, height: 800 } })
  page.setDefaultTimeout(5000)
  const errors = [],
    requests = []
  page.on('pageerror', (error) => errors.push(error.message))
  const items = Array.from({ length: 2000 }, (_, i) => ({
    id: String(i),
    title: '电影 ' + i,
    sourceId: 's',
    mediaKind: 'movie',
    thumbUrl: '/api/thumb/' + i + '?v=1',
  }))
  await page.route('**/*', (r) => {
    const url = new URL(r.request().url())
    if (url.pathname === '/api/library')
      return r.fulfill({
        json: { sources: [{ id: 's', name: '影院' }], allItems: items, movieIds: items.map((x) => x.id) },
      })
    if (url.pathname.startsWith('/api/thumb/')) {
      requests.push(url.pathname)
      if (url.pathname === '/api/thumb/1') return r.fulfill({ status: 404 })
      return r.fulfill({
        contentType: 'image/svg+xml',
        body: '<svg xmlns="http://www.w3.org/2000/svg" width="16" height="9"><rect width="16" height="9" fill="green"/></svg>',
      })
    }
    if (url.pathname.startsWith('/api/')) return r.fulfill({ json: {} })
    return r.fulfill({
      path: path.join(root, url.pathname.startsWith('/assets/') ? path.basename(url.pathname) : 'index.html'),
    })
  })
  await page.goto('http://localhost/browse/movies')
  await page.waitForSelector('[data-play-id="0"] img.loaded')
  await page.waitForFunction(() => document.querySelector('[data-play-id="1"] img')?.style.display === 'none')
  const initial = requests.length
  assert(initial < 80)
  assert((await page.locator('.grid img:not([src])').count()) > 0)
  const content = page.locator('#content')
  await content.evaluate((el) => {
    el.scrollTop = el.scrollHeight
  })
  await page.waitForSelector('[data-play-id="1999"] img.loaded')
  assert(!requests.includes('/api/thumb/1000'))
  await content.evaluate((el) => {
    el.scrollTop = 0
  })
  await page.waitForSelector('[data-play-id="0"] img.loaded')
  items[0].thumbUrl = '/api/thumb/0?v=2'
  await page.evaluate(() => window.dispatchEvent(new Event('online')))
  await page.waitForSelector('[data-play-id="0"] img.loaded[src$="v=2"]')
  assert.deepEqual(errors, [])
  console.log('Covers passed', width, 'initial requests', initial, 'of', items.length)
  await page.close()
}
;(async () => {
  const b = await chromium.launch({ executablePath: process.env.CHROMIUM_PATH })
  try {
    for (const width of [390, 1366]) await check(b, width)
    await checkPreviews(b)
  } finally {
    await b.close()
  }
})().catch((e) => {
  console.error(e)
  process.exitCode = 1
})
