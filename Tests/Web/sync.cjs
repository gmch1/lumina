const { chromium } = require('playwright-core')
const assert = require('node:assert/strict')
const fs = require('node:fs')
const path = require('node:path')
const root = path.resolve(__dirname, '../../Sources/Lumina/Resources/Web')
const bytes = fs.readFileSync(path.resolve(__dirname, '../../android/app/src/androidTest/assets/test.mp4'))
async function check(b, delayed) {
  const page = await b.newPage()
  page.setDefaultTimeout(5500)
  const item = {
    id: 'movie',
    title: '电影',
    sourceId: 's',
    mediaKind: 'movie',
    duration: 12,
    directPlayable: true,
    fingerprint: 'v1',
  }
  let owner, held, onWrite
  const wrote = new Promise((resolve) => {
    onWrite = resolve
  })
  const writes = [],
    errors = []
  page.on('pageerror', (err) => errors.push(err.message))
  await page.route('**/*', (r) => {
    const req = r.request(),
      p = new URL(req.url()).pathname
    if (p === '/api/library')
      return r.fulfill({ json: { progressSessions: true, allItems: [item], movieIds: ['movie'] } })
    if (p.endsWith('/session')) {
      owner = req.postDataJSON().request
      if (delayed) {
        held = r
        return
      }
      return r.fulfill({ json: { ticket: 'test-ticket', resume: 5 } })
    }
    if (p.endsWith('/progress')) {
      const data = req.postDataJSON()
      writes.push(data)
      if (data.ticket === 'test-ticket' && data.position >= 5) onWrite()
      return r.fulfill({ json: { ok: true } })
    }
    if (p.endsWith('.mp4')) {
      const from = Number(req.headers().range?.match(/bytes=(\d+)/)?.[1] || 0)
      return r.fulfill({status:206,contentType:'video/mp4',body:bytes.subarray(from),
        headers:{'Accept-Ranges':'bytes','Content-Range':`bytes ${from}-${bytes.length-1}/${bytes.length}`}})
    }
    if (p.startsWith('/api/')) return r.fulfill({ json: {} })
    return r.fulfill({ path: path.join(root, p.startsWith('/assets/') ? path.basename(p) : 'index.html') })
  })
  await page.goto('http://localhost/watch/movie')
  await page.waitForFunction(() => document.querySelector('video')?.currentTime > 0)
  if (delayed) {
    await page.locator('video').evaluate((v) => {
      v.pause()
      v.currentTime = 3
    })
    await page.waitForFunction(
      () => document.querySelector('#playPauseBtn')?.getAttribute('aria-label') === '播放',
    )
    const flushed = page.waitForResponse((r) => r.url().endsWith('/progress'))
    await page.evaluate(() => window.dispatchEvent(new Event('pagehide')))
    await flushed
    assert.equal(writes[0].request, owner)
    await held.fulfill({ json: { ticket: 'test-ticket', resume: 8 } })
    await page.waitForTimeout(350)
    assert(await page.locator('video').evaluate((v) => v.paused && Math.abs(v.currentTime - 3) < 0.1))
  } else {
    await page.waitForFunction(() => document.querySelector('video').currentTime >= 5)
    await page.locator('video').evaluate((v) => v.pause())
    await wrote
    assert(writes.some((w) => w.ticket === 'test-ticket' && w.position >= 5))
  }
  assert.deepEqual(errors, [])
  await page.close()
  console.log('Playback session passed', delayed ? 'delayed handoff' : 'resume')
}
;(async () => {
  const b = await chromium.launch({
    executablePath: process.env.CHROMIUM_PATH,
    args: ['--autoplay-policy=no-user-gesture-required'],
  })
  try {
    await check(b, true)
    await check(b, false)
  } finally {
    await b.close()
  }
})().catch((err) => {
  console.error(err)
  process.exitCode = 1
})
