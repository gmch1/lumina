import { itemSupportsDirectPlay, itemSupportsRemux } from './media'
import { useEffect, useLayoutEffect, useRef, useState } from 'react'
import { json, post, useKey } from './api'
import SourceForm from './SourceForm'

export function Pin({ close, unlock }) {
  const [digits, setDigits] = useState(''),
    [busy, setBusy] = useState(true),
    [error, setError] = useState(''),
    [wait, setWait] = useState(0)
  const live = useRef(false)
  useEffect(() => {
    live.current = true
    const c = new AbortController()
    json('/api/private/status', { signal: c.signal })
      .then((s) => {
        if (!s.configured) return setError('请先在 Mac 上设置隐私空间密码')
        setWait(s.cooldownSeconds || 0)
        setBusy(false)
      })
      .catch((e) => {
        if (!c.signal.aborted) setError(e.message)
      })
    return () => {
      live.current = false
      c.abort()
    }
  }, [])
  useEffect(() => {
    if (!wait) return
    const t = setTimeout(() => setWait(wait - 1), 1000)
    return () => clearTimeout(t)
  }, [wait])
  async function type(digit) {
    if (busy || wait) return
    setError('')
    const value = digit === 'back' ? digits.slice(0, -1) : digits + digit
    if (value.length < 4) {
      setDigits(value)
      return
    }
    setDigits('')
    setBusy(true)
    try {
      const d = await json('/api/private/unlock', post({ pin: value }))
      if (!d.token) throw Error('解锁失败')
      if (live.current) unlock(d.token)
      else fetch('/api/private/lock', post({}, { 'X-Lumina-Private-Token': d.token })).catch(() => {})
    } catch (e) {
      setWait(e.cooldown || 0)
      setError(e.message)
      setBusy(false)
    }
  }
  useKey((e) => {
    if (e.key === 'Escape') close()
    else if (e.key === 'Backspace') type('back')
    else if (/^\d$/.test(e.key)) type(e.key)
  })
  return (
    <div
      id="pinModal"
      className="pin-modal open"
      onClick={(e) => {
        if (e.target === e.currentTarget) close()
      }}
    >
      <div className="pin-card">
        <button className="pin-close" onClick={close}>
          ✕
        </button>
        <div className="pin-title">解锁隐私空间</div>
        <div className="pin-sub">输入 4 位数字密码</div>
        <div className="pin-dots">
          {[0, 1, 2, 3].map((i) => (
            <div key={i} className={'pin-box' + (i < digits.length ? ' filled' : '')} />
          ))}
        </div>
        <div className="pin-msg">{wait ? '请等待 ' + wait + ' 秒' : error}</div>
        <div className="pin-pad">
          {[1, 2, 3, 4, 5, 6, 7, 8, 9, null, 0, 'back'].map((n) =>
            n === null ? (
              <div key="empty" />
            ) : (
              <button key={n} disabled={busy || !!wait} className="pin-key" onClick={() => type(n)}>
                {n === 'back' ? '⌫' : n}
              </button>
            ),
          )}
        </div>
      </div>
    </div>
  )
}

export function Lightbox({ lib, api, route, photo, setPhoto, modal, actions, toast }) {
  const photos = photo
    ? lib.allItems.filter((i) => i.mediaKind === 'photo' && (!route.source || route.source === i.sourceId))
    : []
  const index = photos.findIndex((i) => i.id === photo?.id)
  const start = useRef()
  function step(n) {
    if (photos[index + n]) setPhoto(photos[index + n])
  }
  useKey((e) => {
    if (!photo || modal) return
    if (e.key === 'ArrowLeft') step(-1)
    if (e.key === 'ArrowRight') step(1)
  })
  const url = photo
    ? api.prefix + '/photo/' + photo.id + (api.token ? '?pt=' + encodeURIComponent(api.token) : '')
    : undefined
  return (
    <div
      className={'lightbox' + (photo ? ' open' : '')}
      id="lightbox"
      onTouchStart={(e) => (start.current = e.touches[0])}
      onTouchEnd={(e) => {
        const t = e.changedTouches[0],
          s = start.current
        if (s && Math.abs(t.clientX - s.clientX) > Math.max(48, 1.3 * Math.abs(t.clientY - s.clientY)))
          step(t.clientX < s.clientX ? 1 : -1)
      }}
    >
      <div className="lightbox-bar">
        <button className="back-btn" onClick={() => setPhoto(null)}>
          ← 返回
        </button>
        <div>
          {photo?.title} {index + 1} / {photos.length}
        </div>
        {actions.remove && (
          <button className="back-btn danger-pill" onClick={() => actions.remove([photo])}>
            删除
          </button>
        )}
      </div>
      <button className="lightbox-nav-btn prev" disabled={index <= 0} onClick={() => step(-1)}>
        ‹
      </button>
      <img id="lightboxImg" key={url} src={url} alt="" onError={() => photo && toast('照片加载失败', true)} />
      <button className="lightbox-nav-btn next" disabled={index + 1 >= photos.length} onClick={() => step(1)}>
        ›
      </button>
    </div>
  )
}

function Menu({ anchor, close, id, children, title }) {
  const node = useRef()
  useLayoutEffect(() => {
    const el = node.current
    const left = Math.max(8, Math.min(innerWidth - el.offsetWidth - 8, anchor.right - el.offsetWidth))
    const top =
      anchor.bottom + el.offsetHeight + 8 > innerHeight
        ? Math.max(8, anchor.top - el.offsetHeight - 6)
        : anchor.bottom + 6
    el.style.setProperty('--menu-top', top + 'px')
    el.style.setProperty('--menu-left', left + 'px')
    function outside(e) {
      if (!el.contains(e.target) && !e.target.closest('.menu-scrim')) close()
    }
    document.addEventListener('pointerdown', outside)
    return () => document.removeEventListener('pointerdown', outside)
  }, [anchor, close])
  return (
    <>
      <div
        className="menu-scrim"
        aria-hidden="true"
        onClick={(e) => {
          e.stopPropagation()
          close()
        }}
      />
      <div id={id} ref={node} className="card-menu open">
        {title && <strong className="menu-title">{title}</strong>}
        {children}
      </div>
    </>
  )
}

export function Dialog(props) {
  const { api, lib, modal, open, close, reload, actions, toast, canCast, showCast, setPhoto } = props
  const { type, item, anchor } = modal
  const [items, setItems] = useState(modal.items)
  const mounted = useRef(false)
  useLayoutEffect(() => {
    mounted.current = true
    return () => {
      mounted.current = false
    }
  }, [])
  const [busy, setBusy] = useState(false),
    [error, setError] = useState('')
  useKey((e) => {
    if (e.key === 'Escape' && !busy) close()
  })
  if (type === 'sourceForm') return <SourceForm {...props} busy={busy} setBusy={setBusy} />
  const button = (id, label, act, danger = false) => (
    <button id={id} className={'card-menu-item' + (danger ? ' danger' : '')} onClick={act}>
      {label}
    </button>
  )
  const run = async (fn) => {
    close()
    try {
      await fn()
      reload()
    } catch (e) {
      toast(e.message, true)
    }
  }
  const backdrop = (e) => {
    if (!busy && e.target === e.currentTarget) close()
  }
  if (type === 'manage')
    return (
      <div className="info-modal open" onClick={backdrop}>
        <div className="info-card">
          <div className="info-head">
            管理媒体库
            <button className="btn-secondary close-icon" aria-label="关闭" onClick={close}>
              ✕
            </button>
          </div>
          {props.lib?.sources?.map((s) => (
            <button key={s.id} className="manage-source" onClick={(e) => actions.menu(e, 'source', s)}>
              {s.name} · {s.kind}　•••
            </button>
          ))}
          <button className="btn-primary" onClick={actions.add}>
            添加媒体库
          </button>
        </div>
      </div>
    )
  if (type === 'source') {
    const path = '/sources/' + item.id
    return (
      <Menu {...{ anchor, close }} id="sourceMenu" title={item.name}>
        {item.kindRaw !== 'local' &&
          button('smEditBtn', '编辑媒体库…', () => open({ type: 'sourceForm', item }))}
        {button('smRenameBtn', '快速重命名', () => {
          const name = prompt('输入新的媒体库名称', item.name)?.trim()
          if (name) run(() => api.request(path + '/rename', { name }))
        })}
        {button('smScrapeBtn', '更新媒体信息', () => {
          close()
          actions.job(path + '/scrape')
        })}
        {button('smRescanBtn', '刷新扫描', () => {
          close()
          actions.job(path + '/scan')
        })}
        {button(
          'smDeleteBtn',
          '移除媒体库',
          () => {
            if (confirm('移除「' + item.name + '」及观看记录？保留原文件。'))
              run(() => api.request(path + '/delete', {}))
          },
          true,
        )}
      </Menu>
    )
  }
  if (type === 'folder')
    return (
      <Menu {...{ anchor, close }} id="folderMenu" title={item.name}>
        {button('fmOpenBtn', '打开文件夹', () => actions.folder(item.path))}
        {actions.remove && button('fmDeleteBtn', '删除文件夹内媒体…', () => actions.remove(item.items), true)}
      </Menu>
    )
  const watched = () => run(() => api.playback(item, 'watched'))
  const reset = () => run(() => api.playback(item, 'reset-progress'))
  const label = item?.isWatched ? '标为未看' : '标为已看'
  if (type === 'item')
    return (
      <Menu {...{ anchor, close }} id="cardMenu" title={item.title}>
        {button('cmPlayStartBtn', item.mediaKind === 'photo' ? '查看照片' : '从头播放', () =>
          actions.play(item, true),
        )}
        {!api.token &&
          item.mediaKind !== 'photo' &&
          [
            ['favorites', '收藏'],
            ['later', '稍后观看'],
          ].map(([list, name]) => {
            const included = lib[list].some((f) => f.id === item.id)
            return (
              <button
                key={list}
                className="card-menu-item"
                onClick={() => run(() => api.request('/saved', { item: item.id, list, saved: !included }))}
              >
                {included ? '移出' : '加入'}
                {name}
              </button>
            )
          })}
        {item.isInProgress && button('cmResetProgressBtn', '移出继续观看', reset)}
        {item.mediaKind !== 'photo' && button('cmToggleWatchedBtn', label, watched)}
        {canCast &&
          !item.isDownloading &&
          item.mediaKind !== 'photo' &&
          button('cmCastBtn', '投屏…', () => showCast(item))}
        {button('cmDetailsBtn', item.mediaKind === 'photo' ? '照片详情' : '影片详情', () =>
          open({ type: 'info', item }),
        )}
        {actions.remove && button('cmDeleteBtn', '删除文件…', () => actions.remove([item]), true)}
      </Menu>
    )
  if (type === 'info') {
    const rows = [
      ['路径', item.relativePath],
      ['来源', [item.sourceName, item.sourceKind].filter(Boolean).join(' · ')],
      ['分辨率', item.width ? item.width + ' × ' + item.height : item.resolutionBadge],
      ['编码', item.videoCodec],
      ['音频', item.audioCodec],
      ['动态范围', item.hdrType],
      ['时长', item.formattedDuration],
      ['大小', item.formattedFileSize],
      ['帧率', item.frameRate],
      ...(item.mediaKind === 'photo'
        ? []
        : [
            [
              '播放方式',
              itemSupportsDirectPlay(item)
                ? '原画直连'
                : itemSupportsRemux(item)
                  ? '无损封装直出'
                  : 'Mac 硬件转码',
            ],
            [
              '观看状态',
              item.isWatched
                ? '已看'
                : item.isInProgress
                  ? '已看 ' + Math.round(item.progress * 100) + '%'
                  : '未看',
            ],
          ]),
    ]
    return (
      <div className="info-modal open" id="infoModal" onClick={backdrop}>
        <div className="info-card">
          <div className="info-head">
            <div className="info-title">{item.title}</div>
            <button className="btn-secondary close-icon" aria-label="关闭" onClick={close}>
              ✕
            </button>
          </div>
          <div className="info-sub">
            {[item.year, item.secondaryTitle, item.episodeCode].filter(Boolean).join(' · ')}
          </div>
          {item.thumbUrl && (
            <img
              className="detail-cover"
              src={item.thumbUrl}
              onError={(e) => {
                e.currentTarget.hidden = true
              }}
              alt=""
            />
          )}
          <div className="btn-row detail-primary">
            <button className="btn-primary" disabled={item.isTempDownload} onClick={() => actions.play(item)}>
              {item.mediaKind === 'photo'
                ? '查看照片'
                : item.isTempDownload
                  ? '下载中'
                  : item.isInProgress
                    ? '继续播放'
                    : '立即播放'}
            </button>
            {canCast && !item.isDownloading && item.mediaKind !== 'photo' && (
              <button className="btn-secondary" onClick={() => showCast(item)}>
                投屏
              </button>
            )}
          </div>
          <div className="info-grid">
            {rows.map(([k, v]) => (
              <div key={k}>
                <div className="info-kv-k">{k}</div>
                <div className="info-kv-v">{v || '—'}</div>
              </div>
            ))}
          </div>
          <div className="btn-row">
            {actions.remove && (
              <button className="btn-danger-ghost" onClick={() => actions.remove([item])}>
                删除文件
              </button>
            )}
            {item.isInProgress && (
              <button className="btn-secondary" onClick={reset}>
                移出继续观看
              </button>
            )}
            {item.mediaKind !== 'photo' && (
              <button className="btn-secondary" onClick={watched}>
                {label}
              </button>
            )}
          </div>
        </div>
      </div>
    )
  }
  if (type !== 'delete' || !actions.remove || !items.length) return null
  const local = items.every((i) => i.sourceKind === '本地')
  async function confirmDelete() {
    setBusy(true)
    setError('')
    const removed = new Set()
    const failures = []
    try {
      // Stay below the server's 256 KiB request limit even for a whole library.
      for (let i = 0; mounted.current && i < items.length; i += 500) {
        const batch = items.slice(i, i + 500)
        const data = await api.request('/items/delete', {
          itemIds: batch.map((i) => i.id),
          fingerprints: Object.fromEntries(batch.map((i) => [i.id, i.fingerprint])),
        })
        for (const id of data.deletedIds || []) removed.add(id)
        failures.push(...(data.failed || []))
      }
      if (removed.size === items.length) {
        toast('已删除 ' + removed.size + ' 项')
        close()
      } else
        setError(failures.map((f) => f.title + ' ' + f.error).join(' · ') || '部分文件未删除，请检查媒体库')
    } catch (e) {
      setError(e.message)
    } finally {
      if (removed.size && !api.controller.signal.aborted) {
        if (props.photo && removed.has(props.photo.id)) {
          const album = props.lib.allItems.filter(
            (i) => i.mediaKind === 'photo' && (!props.route.source || props.route.source === i.sourceId),
          )
          const index = album.findIndex((i) => i.id === props.photo.id)
          const remaining = album.filter((i) => !removed.has(i.id))
          setPhoto(remaining[index] || remaining.at(-1) || null)
        }
        setItems(items.filter((i) => !removed.has(i.id)))
        reload()
      }
      setBusy(false)
    }
  }
  return (
    <div id="deleteMediaModal" className="info-modal open" onClick={backdrop}>
      <div className="info-card">
        <div className="info-title">删除 {items.length} 个媒体文件？</div>
        <div className="info-sub">
          {local ? '本地文件将移至 Mac 废纸篓。' : 'NAS 文件将被永久删除，无法恢复。本地文件移至废纸篓。'}
        </div>
        <div className="del-meta">
          合计 {bytes(items.reduce((sum, i) => sum + (Number(i.fileSize) || 0), 0))}
        </div>
        <div className="del-list">
          {items.map((i) => (
            <div className="del-row" key={i.id}>
              <span className="del-badge">{i.sourceKind}</span>
              <span className="del-path">
                {i.sourceName} / {i.relativePath || i.title}
              </span>
              <span className="del-size">{i.formattedFileSize}</span>
            </div>
          ))}
        </div>
        {error && <div className="del-err">{error}</div>}
        <div className="btn-row">
          <button className="btn-secondary" disabled={busy} onClick={close}>
            取消
          </button>
          {items.length > 0 && (
            <button id="delConfirmBtn" className="btn-danger" disabled={busy} onClick={confirmDelete}>
              {error ? '重试删除' : local ? '移至废纸篓' : '永久删除'}
            </button>
          )}
        </div>
      </div>
    </div>
  )
}
function bytes(count) {
  let index = 0
  while (count >= 1024 && index < 4) {
    count /= 1024
    index++
  }
  return Number(count.toFixed(2)) + ' ' + ['B', 'KB', 'MB', 'GB', 'TB'][index]
}
