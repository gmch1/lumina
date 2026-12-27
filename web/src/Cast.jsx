import { useState, useEffect, useRef, useLayoutEffect } from 'react'
import { useEvent } from './api'
import { fmtTime } from './catalog'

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
    if (action === 'seek') setPos(value)
    if (!silent) {
      setBusy(true)
      setMessage(action === 'refresh' ? '正在搜索设备…' : '正在连接…')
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
      if (action === 'cast' && player?.video.isConnected) player.video.pause()
      if (ticket !== seq.current) return
      setData(result)
      const reported = result.position || 0
      if (action === 'seek') {
        settling.current = Date.now() + 4500
        setPos(value)
      } else if (
        result.active !== active ||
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
          setTrack((list.find((t) => t.language === 'zh') || list[0])?.index ?? -1)
        })
        .catch(() => {})
    return () => c.abort()
  }, [api, item, send])
  useEffect(() => {
    if (!active || paused || busy) return
    const id = setInterval(() => setPos((p) => Math.min(p + 1, duration || Infinity)), 1000)
    return () => clearInterval(id)
  }, [active, paused, busy, duration])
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
      ref={dialog}
      className="info-card"
      onCancel={(e) => {
        e.preventDefault()
        close()
      }}
    >
      <div className="info-head">
        <div className="info-title" id="castHeading">
          投屏
        </div>
        <button className="pin-close" style={{ position: 'static' }} id="castClose" onClick={close}>
          ✕
        </button>
      </div>
      <div id="castTitle" className="info-sub">
        {item?.title}
      </div>
      <div id="castPickSection" hidden={!item}>
        <div className="btn-row">
          <select
            className="hud-select"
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
            id="castSubtitle"
            disabled={busy}
            hidden={!tracks.length}
            value={track}
            onChange={(e) => setTrack(+e.target.value)}
          >
            {options(tracks)}
          </select>
          <button id="castRefresh" className="btn-secondary" disabled={busy} onClick={() => send('refresh')}>
            重新搜索
          </button>
        </div>
        <div className="info-sub">黑屏或无声时可切换到兼容模式</div>
        <div id="castDevices">
          {shared &&
            devices.map((d) => (
              <button key={d.id} className="btn-secondary" disabled={busy} onClick={() => send('cast', d.id)}>
                {d.name}
                <small>{d.address}</small>
              </button>
            ))}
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
      <div id="castControls" hidden={!active}>
        <div id="castPlaying">
          {data.title} · {data.activeDeviceName} · {data.compatible ? '兼容' : '原画'} ·{' '}
          {paused ? '暂停' : '播放中'}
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
    </dialog>
  )
}
