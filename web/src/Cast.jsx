import { useState, useEffect, useRef, useLayoutEffect } from 'react'
import { useEvent } from './api'
import { fmtTime } from './catalog'
import { normLang } from './subtitles'

export default function Cast({ item, player, api, close, onStatus }) {
  const settling = useRef(0)
  const dialog = useRef(),
    seq = useRef(0),
    timer = useRef(),
    seek = useRef()
  const [data, setData] = useState({}),
    [mode, setMode] = useState('auto'),
    [tracks, setTracks] = useState([]),
    [track, setTrack] = useState(-1)
  const [busy, setBusy] = useState(false),
    [message, setMessage] = useState(''),
    [drag, setDrag] = useState(null),
    [pos, setPos] = useState(0)
  const { active, devices = [], duration = 0, paused, subtitles = [] } = data
  const send = useEvent(async (action, device = active, value) => {
    const ticket = ++seq.current
    clearTimeout(timer.current)
    const silent = action === 'list'
    const quiet = action === 'autoOn' || action === 'autoOff'
    if (action === 'seek') setPos(value)
    if (!silent) {
      setBusy(true)
      if (!quiet) setMessage(action === 'refresh' ? '正在搜索设备…' : '正在连接…')
    }
    try {
      const body = {
        action,
        device,
        mode,
        seconds:
          action === 'seek'
            ? value
            : (player?.position() ?? (item?.isInProgress ? item.playbackPosition : 0)),
      }
      if (item) Object.assign(body, { item: item.id, fingerprint: item.fingerprint })
      if (action === 'cast') body.subtitle = track
      if (action === 'subtitle') body.subtitle = value
      const result = await api.request('/cast', silent ? undefined : body)
      if (ticket !== seq.current) return
      if (action === 'cast' && player?.video.isConnected) player.handoff()
      setData(result)
      const reported = result.position || 0
      if (action === 'seek') {
        settling.current = Date.now() + 4500
        setPos(value)
      } else if (
        action === 'cast' ||
        result.active !== active ||
        (result.activeItem && data.activeItem && result.activeItem !== data.activeItem) ||
        Date.now() >= settling.current ||
        Math.abs(pos - reported) <= 4
      ) {
        settling.current = 0
        setPos(reported)
      }
      setMessage('')
      onStatus(result.active ? result.title : '')
      if (action === 'refresh' || result.active) timer.current = setTimeout(() => send('list'), 2000)
    } catch (e) {
      if (ticket === seq.current) {
        if (action === 'seek') {
          settling.current = 0
          setPos(pos)
        }
        setMessage(e.message)
        if (active) timer.current = setTimeout(() => send('list'), 3000)
      }
    } finally {
      if (ticket === seq.current) setBusy(false)
    }
  })
  useLayoutEffect(() => {
    const node = dialog.current
    node.showModal()
    return () => {
      seq.current++
      clearTimeout(timer.current)
      node.close()
    }
  }, [])
  useEffect(() => {
    const c = new AbortController()
    send(item ? 'refresh' : 'list')
    if (item)
      api
        .request('/subtitles/' + item.id, undefined, c.signal)
        .then((d) => {
          if (c.signal.aborted) return
          const list = (d.subtitles || []).filter((t) => t.dlnaSupported !== false)
          setTracks(list)
          setTrack((list.find((t) => t.language === 'zh') || list.find((t) => normLang(t.language) === 'zh') || list[0])?.index ?? -1)
        })
        .catch(() => {})
    return () => c.abort()
  }, [api, item, send])
  useEffect(() => {
    if (!active || paused || busy || data.reconnecting) return
    const id = setInterval(() => setPos((p) => Math.min(p + 1, duration || Infinity)), 1000)
    return () => clearInterval(id)
  }, [active, paused, busy, duration, data.reconnecting])
  const commit = useEvent((e) => {
    if (!busy) send('seek', active, Number(e.target.value))
    setDrag(null)
  })
  useEffect(() => {
    const node = seek.current
    node.addEventListener('change', commit)
    return () => node.removeEventListener('change', commit)
  }, [commit])
  const shared = item && data.sources?.includes(item.sourceId)
  function options(list) {
    return (
      <>
        <option value="-1">字幕：关闭</option>
        {list.map((t) => (
          <option key={t.index} value={t.index}>
            {t.label}
          </option>
        ))}
      </>
    )
  }
  return (
    <dialog
      id="castDialog"
      aria-labelledby="castHeading"
      ref={dialog}
      className="info-card"
      onCancel={(e) => {
        e.preventDefault()
        close()
      }}
    >
      <div className="info-head">
        <div className="info-title" id="castHeading">
          {active ? '投屏遥控器' : '投屏'}
        </div>
        <button
          className="pin-close"
          style={{ position: 'static' }}
          aria-label="关闭"
          id="castClose"
          onClick={close}
        >
          ✕
        </button>
      </div>
      <div id="castControls" hidden={!active}>
        <div id="castPlaying">
          <div className="cast-state">
            <span>{data.reconnecting ? '正在重连…' : paused ? '已暂停' : '播放中'}</span>{' '}
            {data.activeDeviceName} · {data.compatible ? '兼容' : '原画'}
          </div>
          <strong>{data.title}</strong>
        </div>
        <div id="castSeekRow" hidden={duration <= 1}>
          <span className="cast-time">{fmtTime(drag ?? pos)}</span>
          <input
            id="castSeek"
            type="range"
            ref={seek}
            min="0"
            max={Math.floor(duration)}
            aria-label="播放位置"
            disabled={busy}
            value={Math.floor(drag ?? pos)}
            onChange={(e) => setDrag(+e.target.value)}
            onPointerCancel={() => setDrag(null)}
          />
          <span className="cast-time">{fmtTime(duration)}</span>
        </div>
        {!!subtitles.length && (
          <select
            id="castActiveSubtitle"
            className="hud-select"
            disabled={busy}
            value={data.subtitle ?? -1}
            onChange={(e) => send('subtitle', active, +e.target.value)}
          >
            {options(subtitles)}
          </select>
        )}
        {data.nextTitle && (
          <div className="btn-row cast-next">
            <button
              className="btn-secondary"
              title={data.nextTitle}
              disabled={busy}
              onClick={() => send('next')}
            >
              下一集
            </button>
            <label>
              <input
                type="checkbox"
                checked={!!data.autoNext}
                disabled={busy}
                onChange={(e) => send(e.target.checked ? 'autoOn' : 'autoOff')}
              />{' '}
              自动连播
            </label>
          </div>
        )}
        <div className="btn-row">
          <button
            className="btn-primary"
            data-transport={paused ? 'play' : 'pause'}
            id="castPlayPauseBtn"
            disabled={busy}
            onClick={() => send(paused ? 'play' : 'pause')}
          >
            {paused ? '继续' : '暂停'}
          </button>
          <button
            className="btn-danger-ghost"
            data-transport="stop"
            disabled={busy}
            onClick={() => send('stop')}
          >
            停止投屏
          </button>
        </div>
      </div>
      <div id="castMessage" role="status">
        {message ||
          (item && !shared
            ? '请在 Mac「投屏」设置中勾选这个媒体库'
            : item && !devices.length
              ? '请开启投影仪的投屏接收功能'
              : !item && !active
                ? '当前没有投屏'
                : '')}
      </div>
      <section id="castPickSection" hidden={!item}>
        {item && data.activeItem !== item.id && <div id="castTitle">{item.title}</div>}
        <div className="cast-pick-head">
          <strong>{active ? '切换设备' : '选择设备'}</strong>
          <button id="castRefresh" disabled={busy} onClick={() => send('refresh')}>
            重新搜索
          </button>
        </div>
        <div id="castDevices">
          {shared &&
            devices.map((d) => (
              <button
                key={d.id}
                className={active === d.id ? 'active' : ''}
                disabled={busy}
                onClick={() => send('cast', d.id)}
              >
                <svg
                  width="24"
                  height="24"
                  viewBox="0 0 24 24"
                  fill="none"
                  stroke="currentColor"
                  strokeWidth="1.7"
                  aria-hidden="true"
                >
                  <rect x="2" y="4" width="20" height="14" rx="3" />
                  <path d="M8 21h8M12 18v3" />
                </svg>
                <span>
                  {d.name}
                  <small>{d.address}</small>
                </span>
                <b>{active === d.id ? '投屏中' : data.recentDevice === d.id ? '上次使用' : '投屏 ›'}</b>
              </button>
            ))}
        </div>
        {shared && devices.length > 0 && (
          <>
            <div className="cast-options">
              <select
                className="hud-select"
                aria-label="播放方式"
                id="castMode"
                disabled={busy}
                value={mode}
                onChange={(e) => setMode(e.target.value)}
              >
                <option value="auto">自动</option>
                <option value="direct">原画</option>
                <option value="compat">兼容</option>
              </select>
              <select
                className="hud-select"
                aria-label="投屏字幕"
                id="castSubtitle"
                disabled={busy}
                hidden={!tracks.length}
                value={track}
                onChange={(e) => setTrack(+e.target.value)}
              >
                {options(tracks)}
              </select>
            </div>
            <div className="info-sub">黑屏或没有声音时，选择「兼容」后重新投屏。</div>
          </>
        )}
      </section>
    </dialog>
  )
}
