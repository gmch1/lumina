const assert = require('node:assert/strict')
const path = require('node:path')
const fs = require('node:fs')
const { chromium } = require('playwright-core')
const root = path.resolve(__dirname, '../../Sources/Lumina/Resources/Web')
const clip = fs.readFileSync(path.resolve(__dirname, '../../android/app/src/androidTest/assets/test.mp4'))

async function check(b, scenario) {
  const p = await b.newPage()
  p.setDefaultTimeout(10500)
  const errors = [],
    loads = []
  p.on('pageerror', (err) => errors.push(err.message))
  const item = {
    id: 'one',
    title: '电影',
    mediaKind: 'movie',
    duration: 12,
    directPlayable: true,
    sourceId: 's',
  }
  await p.route('**/*', (r) => {
    const request = r.request(),
      url = new URL(request.url()).pathname
    if (url === '/api/library')
      return r.fulfill({
        json: {
          allItems: [item],
          movieIds: ['one'],
          sources: [{ id: 's', name: '客厅' }],
        },
      })
    if (url.endsWith('.mp4')) {
      if (request.method() !== 'HEAD') loads.push(url)
      if (scenario === 'missing') return r.fulfill({ status: 404 })
      if (
        (scenario === 'ambiguous' && request.method() !== 'HEAD') ||
        (scenario === 'lost' && loads.length <= 5) ||
        scenario === 'exit' ||
        (scenario === 'temporary' && loads.length === 1)
      )
        return r.fulfill({ status: 503 })
      const from = Number(request.headers().range?.match(/bytes=(\d+)/)?.[1] || 0)
      return r.fulfill({
        status: 206,
        contentType: 'video/mp4',
        body: clip.subarray(from),
        headers: {
          'Accept-Ranges': 'bytes',
          'Content-Range': 'bytes ' + from + '-' + (clip.length - 1) + '/' + clip.length,
        },
      })
    }
    if (url.startsWith('/api/')) return r.fulfill({ json: {} })
    return r.fulfill({
      path: path.join(root, url.startsWith('/assets/') ? path.basename(url) : 'index.html'),
    })
  })
  await p.goto('http://localhost/watch/one?t=3')
  if (scenario === 'exit') {
    await p.getByText(/正在重试/).waitFor()
    await p.click('#closePlayerBtn')
    await p.waitForTimeout(1000)
    assert.equal(loads.length, 1)
  } else if (scenario === 'missing' || scenario === 'lost' || scenario === 'ambiguous') {
    await p.locator('.player-error-card').waitFor()
    assert.match(
      await p.innerText('.player-error-card'),
      scenario === 'missing' ? /未找到文件/ : scenario === 'ambiguous' ? /兼容播放/ : /播放中断/,
    )
    assert.equal(loads.length, scenario === 'missing' ? 1 : 4)
    if (scenario === 'lost') {
      // Manual skips after exhaustion must coalesce, then get a new retry budget.
      await p.evaluate(() => {
        for (const code of ['ArrowLeft', 'ArrowRight', 'ArrowLeft', 'ArrowRight'])
          document.body.dispatchEvent(new KeyboardEvent('keydown', { code, bubbles: true }))
      })
      await p.waitForFunction(() => document.querySelector('video')?.currentTime >= 10)
      assert.equal(loads.length, 6)
    }
  } else {
    await p.waitForFunction(() => document.querySelector('video')?.currentTime > 3)
    if (scenario === 'paused' || scenario === 'metadata') {
      const at = await p.locator('video').evaluate(async (v, reset) => {
        v.pause()
        if (reset) {
          const done = new Promise((resolve) => v.addEventListener('seeked', resolve, { once: true }))
          v.currentTime = 0
          await done
        }
        return v.currentTime
      }, scenario === 'metadata')
      await p.waitForFunction(
        () =>
          document.querySelector('#playPauseBtn[aria-label="播放"]') &&
          document.querySelector('video').paused,
      )
      await p.locator('video').evaluate((v) => {
        window.reloaded = false
        v.addEventListener('loadedmetadata', () => (window.reloaded = true), { once: true })
        if (v.currentTime === 0) {
          for (const type of ['canplay', 'playing', 'seeked'])
            document.addEventListener(type, (e) => e.stopImmediatePropagation(), true)
        }
        Object.defineProperty(v, 'error', {
          value: { code: 2 },
          configurable: true,
        })
        v.dispatchEvent(new Event('error'))
        delete v.error
      })
      await p.getByText(/正在重试/).waitFor()
      await p.waitForFunction((t) => {
        const v = document.querySelector('video')
        return (
          window.reloaded &&
          !document.querySelector('.player-loading.show') &&
          v.paused &&
          Math.abs(v.currentTime - t) < 0.1
        )
      }, at)
    }
    assert.equal(loads.length, 2)
  }
  assert(loads.every((x) => x === '/api/direct/one.mp4'))
  assert.deepEqual(errors, [])
  await p.close()
  console.log('Recovery passed', scenario)
}
async function checkPrivateProbe(browser) {
  const p = await browser.newPage()
  p.setDefaultTimeout(5000)
  await p.addInitScript(() => {
    sessionStorage.setItem('lumina.web.private.token', 'session')
    const original = window.fetch
    window.fetch = (url, options) => {
      if (options?.method === 'HEAD')
        return new Promise((resolve, reject) => {
          window.probing = true
          options.signal.addEventListener('abort', () => {
            window.probeAborted = true
            reject(new DOMException('cancelled', 'AbortError'))
          })
        })
      return original(url, options)
    }
  })
  await p.route('**/*', (r) => {
    const url = new URL(r.request().url()).pathname
    if (url.endsWith('/library'))
      return r.fulfill({
        json: { allItems: [{ id: 'one', title: '测试', directPlayable: true, mediaKind: 'movie' }] },
      })
    if (url.endsWith('.mp4')) return r.fulfill({ status: 503 })
    if (url.startsWith('/api/')) return r.fulfill({ json: {} })
    return r.fulfill({
      path: path.join(root, url.startsWith('/assets/') ? path.basename(url) : 'index.html'),
    })
  })
  await p.goto('http://localhost/private/watch/one')
  await p.waitForFunction(() => window.probing)
  await p.keyboard.press('Control+Shift+L')
  await p.waitForFunction(() => window.probeAborted && !sessionStorage.getItem('lumina.web.private.token'))
  await p.close()
  console.log('Recovery passed private HEAD cancellation')
}
;(async () => {
  const b = await chromium.launch({
    executablePath: process.env.CHROMIUM_PATH,
    args: ['--autoplay-policy=no-user-gesture-required'],
  })
  try {
    await checkPrivateProbe(b)
    await Promise.all(
      ['temporary', 'missing', 'lost', 'exit', 'paused', 'metadata', 'ambiguous'].map((s) => check(b, s)),
    )
  } finally {
    await b.close()
  }
})().catch((e) => {
  console.error(e)
  process.exitCode = 1
})
