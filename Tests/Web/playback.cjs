// Exercise the exported client against the bundled, silent H.264 test clip.
const assert = require('node:assert/strict')
const path = require('node:path')
const fs = require('node:fs')
const { chromium } = require('playwright-core')
const root = path.resolve(__dirname, '../../Sources/Lumina/Resources/Web')
const sample = fs.readFileSync(path.resolve(__dirname, '../../android/app/src/androidTest/assets/test.mp4'))
const item = {
  id: 'one',
  title: '测试 <电影>',
  sourceId: 's',
  mediaKind: 'episode',
  seriesKey: 'show',
  duration: 12,
  relativePath: 'A/test.mp4',
  fingerprint: 'v1',
  directPlayable: true,
}
async function check(browser, privateSpace) {
  const page = await browser.newPage({
    viewport: { width: privateSpace ? 390 : 1280, height: 810 },
  })
  page.setDefaultTimeout(5000)
  const errors = [],
    requests = [],
    tracks = [],
    writes = []
  page.on('pageerror', (e) => errors.push(e.message))
  page.on('crash', () => errors.push('crash'))
  if (privateSpace)
    await page.addInitScript(() => sessionStorage.setItem('lumina.web.private.token', 'token'))
  await page.route('**/*', (r) => {
    const req = r.request(),
      u = new URL(req.url()),
      p = u.pathname
    requests.push(p)
    if (p.startsWith('/api/')) {
      if (privateSpace && !['/api/info', '/api/library', '/api/console'].includes(p))
        assert(p.startsWith('/api/private/'))
      if (p.endsWith('/library'))
        return r.fulfill({
          json: {
            progressSessions:true,
            sources: [{ id: 's', name: '电影' }],
            allItems: [item, { ...item, id: 'two', seasonNumber: 2, sourceId: 'other' }],
            movieIds: ['one'],
            series: [{ id: 'show', title: '剧集', seasons: [1, 2], episodeIds: ['one', 'two'] }],
          },
        })
      if (p.endsWith('/audio-tracks/one'))
        return r.fulfill({
          json: {
            tracks: [
              { index: 0, language: 'en', label: 'English' },
              { index: 1, language: 'zh', label: '中文' },
            ],
          },
        })
      if (p.endsWith('/subtitles/one'))
        return r.fulfill({
          json: {
            subtitles: [
              {
                embedded: true,
                label: '中文',
                language: 'zh',
                index: 0,
                url: p + '/0.vtt',
              },
            ],
          },
        })
      if (p.endsWith('.vtt')) {
        tracks.push(u)
        return r.fulfill({
          contentType: 'text/vtt',
          body: 'WEBVTT\n\n00:00:00.000 --> 00:00:11.000\n字幕测试\n\n',
        })
      }
      if (p.endsWith('.mp4')) {
        if (privateSpace) assert.equal(u.searchParams.get('pt'), 'token')
        const from = Number(req.headers().range?.match(/bytes=(\d+)/)?.[1] || 0)
        return r.fulfill({
          status: 206,
          headers: {
            'Accept-Ranges': 'bytes',
            'Content-Range': 'bytes ' + from + '-' + (sample.length - 1) + '/' + sample.length,
          },
          contentType: 'video/mp4',
          body: sample.subarray(from),
        })
      }
      if (p.endsWith('/session')) return r.fulfill({json:{ticket:'current-owner'}})
      if (p.endsWith('/progress')) {
        assert(req.postDataJSON().ticket==='current-owner' || req.postDataJSON().request)
        assert(req.postDataJSON().sequence>0)
        writes.push(req.postDataJSON())
        if (!privateSpace && writes.length === 1)
          return r.fulfill({ status: 503, json: { error: 'unavailable' } })
      }
      return r.fulfill({ json: {} })
    }
    if (p.startsWith('/assets/')) return r.fulfill({ path: path.join(root, path.basename(p)) })
    if (req.resourceType() === 'document') return r.fulfill({ path: path.join(root, 'index.html') })
    return r.abort()
  })
  await page.goto('http://localhost/' + (privateSpace ? 'private' : ''))
  await page.locator('[data-play-id=one]').first().click()
  await page.waitForFunction(() => document.querySelector('video')?.currentTime > 0)
  assert.equal(new URL(page.url()).pathname, privateSpace ? '/private' : '/watch/one')
  const video = page.locator('video')
  await page.waitForFunction(() =>
    [...document.querySelector('video').textTracks].some((t) => t.mode === 'showing' && t.cues?.length),
  )
  const transport = await page.locator('.transport button').evaluateAll((buttons) =>
    buttons.map((b) => {
      const { x, y, width, height } = b.getBoundingClientRect()
      return { x: x + width / 2, y, width, height }
    }),
  )
  const [back, center, forward] = transport
  assert(transport.every((b) => b.width === b.height && b.width === center.width && b.y === center.y))
  if (privateSpace) {
    const width = page.viewportSize().width
    assert(Math.abs(center.x - width / 2) < 1)
    assert(back.x < width / 4 && forward.x > width * 0.75)
  }
  if (privateSpace) {
    const main = page.locator('#playPauseBtn')
    const background = await main.evaluate((el) => getComputedStyle(el).backgroundColor)
    await main.hover()
    assert.equal(await main.evaluate((el) => getComputedStyle(el).backgroundColor), background)
    assert.equal(await main.locator('svg').evaluate((el) => el.getBoundingClientRect().width), 28)
    await page.locator('#seekbarWrap').hover()
    const preview = await page.locator('.seekbar-preview').boundingBox()
    assert(preview && preview.y + preview.height <= center.y, 'Preview overlaps playback buttons')
    for (const w of [880, 390]) {
      await page.setViewportSize({ width: w, height: w === 880 ? 1100 : 810 })
      assert(await page.locator('.player-hud-top').evaluate((el) => el.scrollWidth <= el.clientWidth))
    }
  }
  await page.focus('#speedSelect')
  await page.selectOption('#speedSelect', '1.25')
  await page.keyboard.press('m')
  assert(await video.evaluate((v) => v.muted))
  await page.locator('#playOptions').click()
  await page.getByText('延后 0.5 秒').click()
  assert.equal(
    await video.evaluate((v) => [...v.textTracks].find((t) => t.mode === 'showing').cues[0].startTime),
    0.5,
  )
  await page.getByText('铺满屏幕（裁切边缘）').click()
  assert.equal(await video.evaluate((v) => getComputedStyle(v).objectFit), 'cover')
  await page.locator('.play-options').getByText('关闭', { exact: true }).click()
  const box = await video.boundingBox()
  const x = box.width / 2,
    y = box.height / 2
  await page.mouse.move(x, y)
  await page.mouse.down()
  await page.waitForFunction(() => document.querySelector('video').playbackRate === 2)
  await page.mouse.up()
  assert.equal(await video.evaluate((v) => v.playbackRate), 1.25)
  await video.evaluate((v) => v.pause())
  const pos = await video.evaluate((v) => v.currentTime)
  await page.mouse.down()
  await page.mouse.move(x + box.width * 0.25, y, { steps: 5 })
  await page.mouse.up()
  await page.waitForFunction((t) => document.querySelector('video').currentTime > t + 2, pos)
  const before = tracks.length
  const newTrack = page.waitForResponse(
    (r) => r.url().includes('.vtt') && +new URL(r.url()).searchParams.get('offset') >= 5,
  )
  await video.evaluate((v) => {
    v.pause()
    v.currentTime = 6
  })
  await newTrack
  assert(tracks.length > before)
  await page.selectOption('#subtitleSelect', '-1')
  await page.waitForFunction(() =>
    [...document.querySelector('video').textTracks].every((t) => t.mode === 'disabled'),
  )
  assert.equal(
    await video.evaluate((v) =>
      [...v.textTracks].reduce((n, t) => {
        t.mode = 'hidden'
        return n + t.cues.length
      }, 0),
    ),
    0,
  )
  await page.selectOption('#subtitleSelect', '0')
  await page.selectOption('#qualitySelect', '720p_3m')
  await page.waitForFunction(
    () =>
      document.querySelector('video').src.includes('transcode') &&
      document.querySelector('video').currentTime > 0,
  )
  const sid = await video.evaluate((v) => new URL(v.src).searchParams.get('sid'))
  assert(sid && tracks.every((t) => t.searchParams.get('sid') === sid))
  for (
    let i = 0;
    i < 50 && (!writes.some((w) => w.position >= 5) || (!privateSpace && writes.length < 2));
    i++
  )
    await page.waitForTimeout(50)
  assert(writes.some((w) => w.fingerprint === 'v1' && w.position >= 5))
  if (privateSpace) {
    await page.keyboard.press('Control+Shift+L')
    await page.waitForFunction(() => !sessionStorage.getItem('lumina.web.private.token'))
  } else {
    await page.locator('#closePlayerBtn').click()
    await page.waitForURL('http://localhost/')
    assert(writes.length >= 2)
    assert.deepEqual(writes[0], writes[1])
    await page.locator('[data-open-source]').first().click()
    await page.locator('[data-src-mode=folders]').click()
    await page.locator('[data-play-id=one]').waitFor()
    await page.goto('http://localhost/series/show?s=2')
    await page.locator('.grid [data-play-id=two]').waitFor()
    await page.locator('[data-season="1"]').click()
    await page.locator('.grid [data-play-id=one]').waitFor()
    await page.goto('http://localhost/watch/one?t=3')
    await page.waitForFunction(() => document.querySelector('video')?.currentTime >= 3)
    await page.locator('#playerStatsBtn').click()
    await page.waitForFunction(() =>
      /首帧耗时\s*\d+ ms/.test(document.querySelector('.web-stats-panel')?.innerText),
    )
    await page.locator('#playerStatsBtn').click()
    // Simulate a cold range even when Chromium cached the entire fixture.
    await video.evaluate((v) => {
      v.pause()
      Object.defineProperty(v, 'buffered', { value: { length: 0 }, configurable: true })
      const descriptor = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'currentTime')
      window.seeks = []
      Object.defineProperty(v, 'currentTime', {
        get() {
          return descriptor.get.call(v)
        },
        set(t) {
          window.seeks.push(t)
          descriptor.set.call(v, t)
        },
        configurable: true,
      })
      for (const code of ['ArrowLeft', 'ArrowLeft', 'ArrowRight', 'ArrowLeft', 'ArrowRight'])
        document.body.dispatchEvent(new KeyboardEvent('keydown', { code, bubbles: true }))
    })
    await page.waitForFunction(() => window.seeks.length > 0)
    assert.deepEqual(await page.evaluate(() => window.seeks), [10])
    await page.locator('#closePlayerBtn').click()
  }
  await page.locator('video').waitFor({ state: 'detached' })
  if (!privateSpace) {
    await page.goto('http://localhost/watch/one')
    await page.locator('#playOptions').click()
    await page.locator('#audioSelect').selectOption('1')
    await page.waitForFunction(() => document.querySelector('video').src.includes('audio=1'))
    await page.locator('.play-options input').check()
    await page.locator('.play-options').getByText('关闭', { exact: true }).click()
    // Wait for a decoded frame after the audio stream switch before exercising fullscreen.
    await page.waitForFunction(() => document.querySelector('video').readyState >= 2)
    await page.mouse.move(200, 200)
    await page.locator('#fsBtn').click()
    await page.waitForFunction(
      () => (document.fullscreenElement || document.webkitFullscreenElement)?.id === 'playerOverlay',
      undefined,
      { timeout: 10000 },
    )
    await video.evaluate((v) => v.dispatchEvent(new Event('ended')))
    await page.waitForURL('http://localhost/watch/two')
    await page.waitForFunction(() => document.querySelector('video').src.includes('two.mp4'))
    assert(
      await page.evaluate(
        () => (document.fullscreenElement || document.webkitFullscreenElement)?.id === 'playerOverlay',
      ),
    )
  }
  assert(!requests.some((x) => x.startsWith('/_next/')))
  assert.deepEqual(errors, [])
  console.log('Playback passed:', privateSpace ? 'private' : 'normal')
  await page.close()
}
;(async () => {
  const browser = await chromium.launch({
    executablePath: process.env.CHROMIUM_PATH,
    args: ['--autoplay-policy=no-user-gesture-required'],
  })
  try {
    await check(browser, false)
    await check(browser, true)
  } finally {
    await browser.close()
  }
})().catch((e) => {
  console.error(e)
  process.exitCode = 1
})
