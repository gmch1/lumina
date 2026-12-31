// Browser acceptance tests. No requests, including destructive operations, reach a real server.
const { chromium } = require('playwright-core')
const path = require('node:path')
const assert = require('node:assert/strict')
const web = path.resolve(__dirname, '../../Sources/Lumina/Resources/Web')
async function check(b, width) {
  const p = await b.newPage({ viewport: { width, height: 820 }, hasTouch: width === 390 })
  p.setDefaultTimeout(6000)
  const errors = [],
    writes = []
  p.on('pageerror', (e) => errors.push(e.message))
  const movie = {
    sourceId: 's',
    title: 'Film',
    mediaKind: 'movie',
    sourceKind: 'SMB',
    duration: 60,
    fileSize: 1024,
    fingerprint: 'v1',
    relativePath: 'Album/2026/1.mp4',
    directPlayable: true,
  }
  let items = [
    { ...movie, id: '1', isInProgress: true, progress: 0.4, playbackPosition: 24 },
    { ...movie, id: '2', title: 'Another', duration: 90, isDownloading: true },
    ...['a', 'b'].map((id) => ({ ...movie, id, title: 'Photo ' + id, mediaKind: 'photo' })),
  ]
  let deletion = false
  const saved = {favorites:[],later:[]}
  let polls = -1,
    tries = 0
  await p.route('**/*', (r) => {
    const req = r.request(),
      u = new URL(req.url()).pathname
    if (!u.startsWith('/api/'))
      return r.fulfill({ path: path.join(web, u.startsWith('/assets/') ? path.basename(u) : 'index.html') })
    if (req.method() === 'POST') writes.push([u, req.postDataJSON()])
    if (u === '/api/info') return r.fulfill({ json: { allowFileDeletion: deletion, saved, scanWarnings: {s:'登录失败，请检查账号和密码'} } })
    if (u === '/api/saved') {
      const change=req.postDataJSON()
      saved[change.list]=change.saved?[change.item]:[]
      return r.fulfill({json:{ok:true}})
    }
    if (u === '/api/scan') polls = 0
    if (u === '/api/console' && polls >= 0) {
      polls++
      if (polls === 3) items[0].title = '扫描完成'
      return r.fulfill({ json: { hasActiveTasks: polls === 2 } })
    }
    if (u === '/api/library')
      return r.fulfill({
        json: {
          sources: [{ id: 's', kind: 'SMB', kindRaw: 'smb', name: '家庭', host: 'old.invalid', port: 445, username: 'viewer', share: 'Films', hasPassword: true }],
          allItems: items,
          continueWatchingIds: ['2', '1'],
          recentlyAddedIds: ['1'],
          movieIds: ['1', '2'],
          homeMediaIds: ['a', 'b'],
        },
      })
    if (u.startsWith('/api/photo'))
      return r.fulfill({ contentType: 'image/svg+xml', body: '<svg xmlns="http://www.w3.org/2000/svg"/>' })
    if (u === '/api/items/delete') {
      if (!tries++) return r.fulfill({ status: 503, json: { error: '模拟失败' } })
      const { itemIds, fingerprints } = req.postDataJSON()
      assert(itemIds.every((id) => fingerprints[id] === 'v1'))
      const deletedIds = itemIds.slice(0, 1)
      const failed = itemIds.slice(1).map((id) => ({ id, title: 'Another', error: '模拟部分失败' }))
      items = items.filter((i) => !deletedIds.includes(i.id))
      return r.fulfill({ json: { deletedIds, failed } })
    }
    if (u.endsWith('/watched'))
      items.find((i) => i.id === u.split('/').at(-2)).isWatched = req.postDataJSON().watched
    return r.fulfill({ json: { itemCount: 30, skippedCount: 3 } })
  })
  const click = (s) => p.locator(s).first().click()
  const button = (name) => p.getByRole('button', { name, exact: true }).first().click()
  await p.goto('http://localhost/')
  await p.locator('[data-more-id="1"]').waitFor()
  const banner = p.locator('.resume-banner')
  assert.equal(await p.locator('[data-play-id="1"]').count(), 1)
  assert.equal(await banner.locator('progress').getAttribute('value'), '0.4')
  assert.equal(await banner.locator('[data-play-id]').getAttribute('data-play-id'), '1')
  assert.match(await banner.innerText(), /还剩 1 分钟/)
  await banner.getByRole('button', { name: '更多操作' }).click()
  await p.locator('#cmDetailsBtn').waitFor()
  await p.keyboard.press('Escape')
  await p.locator('.scan-warning').waitFor({state:'attached'})
  for (const [key, label] of [['favorites','收藏'],['later','稍后观看']]) {
    await click('[data-more-id="1"]')
    await button('加入'+label)
    await p.locator('[data-section='+key+']').waitFor()
    assert.deepEqual(saved[key], ['1'])
    await click('[data-more-id="1"]')
    await button('移出'+label)
    await p.locator('[data-section='+key+']').waitFor({state:'detached'})
  }
  await p.evaluate(() => window.dispatchEvent(new Event('offline')))
  await p.locator('.reconnect').waitFor()
  await p.evaluate(() => window.dispatchEvent(new Event('online')))
  await p.locator('.reconnect').waitFor({ state: 'detached' })
  await click('[data-more-id="1"]')
  assert.equal(await p.locator('#cmDeleteBtn').count(), 0)
  await p.keyboard.press('Escape')
  deletion = true
  if (width === 390) {
    await click('[data-tab=more]')
    await button('刷新全部')
  } else await click('#refreshBtn')
  await banner.getByText('扫描完成', { exact: true }).waitFor()
  await click('[data-more-id="1"]')
  await click('#cmDetailsBtn')
  assert.match(await p.locator('#infoModal').innerText(), /原画直连[\s\S]*40%/)
  await p.keyboard.press('Escape')
  await click('[data-play-id=a]')
  await click('#lightbox .danger-pill')
  await click('#delConfirmBtn')
  await button('重试删除')
  await p
    .locator('#lightbox.open')
    .getByText(/Photo b/)
    .waitFor()
  await p.keyboard.press('Escape')
  if (width === 390) {
    await click('[data-tab=more]')
    await click('#addSourceSideBtn')
  } else await click('#addSourceTopBtn')
  if (width === 390) {
    for (const w of [320, 375, 390]) {
      await p.setViewportSize({ width: w, height: 820 })
      const bar = p.locator('.add-source-card > .proto-bar')
      assert(await bar.evaluate(el => el.scrollWidth <= el.clientWidth), 'Protocol overflow at ' + w)
      assert.equal(await bar.locator('button').count(), 5)
    }
  }
  await p.fill('#asHost', 'smb://nas.local/video/电影')
  assert.equal(await p.inputValue('#asShare'), 'video')
  await p.fill('#asPassword', 'fixture')
  await p.fill('#asQuickUrl', 'https://second.invalid:9443/video')
  assert.equal(await p.inputValue('#asPassword'), '')
  await p.locator('#addSourceModal input[type=checkbox]').last().check()
  await p.locator('#addSourceModal input[type=checkbox]').first().uncheck()
  assert.equal(await p.inputValue('#asPort'), '9443')
  await click('#asSubmitBtn')
  await p.getByText(/共索引 30 .*跳过 3/).waitFor()
  assert.equal(writes.find(([url]) => url === '/api/sources')[1].allowInsecureTLS, false)
  if (width === 390) await click('[data-tab=more]')
  await click('[data-src-more=s]')
  await click('#smEditBtn')
  await click('[data-proto=ftps]')
  await p.locator('#addSourceModal input[type=checkbox]').check()
  await click('[data-proto=smb]')
  await click('#asSubmitBtn')
  await p.locator('#addSourceModal').waitFor({state:'detached'})
  const initial = writes.find(([url]) => url.endsWith('/sources/s/update'))[1]
  assert.equal(initial.allowInsecureTLS, false)
  assert.equal(initial.password, '')
  if (width === 390 && !(await p.locator('[data-src-more=s]').first().isVisible())) await click('[data-tab=more]')
  await click('[data-src-more=s]')
  await click('#smEditBtn')
  await p.fill('#asHost', 'changed.invalid')
  await click('#asSubmitBtn')
  await p.locator('.as-error').getByText(/重新输入密码/).waitFor()
  assert.equal(writes.filter(([url]) => url.endsWith('/sources/s/update')).length, 1)
  await p.fill('#asPassword', 'fixture')
  await click('#asSubmitBtn')
  await p.locator('#addSourceModal').waitFor({state:'detached'})
  assert.equal(writes.filter(([url]) => url.endsWith('/sources/s/update')).length, 2)
  if (width === 390) await p.keyboard.press('Escape')
  await click('[data-open-source]')
  await click('[data-src-mode=folders]')
  await click('[data-folder-path="Album"]')
  await click('[data-folder-path="Album/2026"]')
  await p.goBack()
  await p.locator('[data-folder-path="Album/2026"]').waitFor()
  await p.goBack()
  await p.locator('[data-folder-path="Album"]').waitFor()
  await p.goBack()
  await click('[data-section=movies]')
  await p.selectOption('[aria-label=排序]', 'duration')
  assert.equal(await p.locator('.grid .card').first().getAttribute('data-play-id'), '2')
  await p.selectOption('[aria-label=观看状态]', 'playing')
  assert.equal(await p.locator('.grid .card').count(), 1)
  await p.selectOption('[aria-label=观看状态]', '')
  await button('紧凑视图')
  await button('多选')
  await button('全选')
  await button('标为已看')
  await p.waitForFunction(() => document.querySelectorAll('.grid .watched-badge').length === 2)
  assert.equal(writes.filter(([url, body]) => url.endsWith('/watched') && body.watched === true).length, 2)
  await button('多选')
  await button('全选')
  await button('删除…')
  await p.getByText(/合计 2 KB/).waitFor()
  await click('#delConfirmBtn')
  await p.getByText(/模拟部分失败/).waitFor()
  const original = writes.at(-1)[1].itemIds
  assert.equal(original.length, 2)
  assert.equal(await p.locator('.del-row').count(), 1)
  await button('重试删除')
  await p.waitForFunction(() => !document.querySelector('#deleteMediaModal'))
  assert.deepEqual(writes.at(-1)[1].itemIds, original.slice(1))
  assert.deepEqual(errors, [])
  console.log('Library actions passed', width)
  await p.close()
}
;(async () => {
  const b = await chromium.launch({ executablePath: process.env.CHROMIUM_PATH })
  try {
    for (const w of [390, 1360]) await check(b, w)
  } finally {
    await b.close()
  }
})().catch((e) => {
  console.error(e)
  process.exitCode = 1
})
