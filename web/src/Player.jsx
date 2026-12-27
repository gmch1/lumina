import { useRef, useLayoutEffect, useMemo, useState } from 'react'
import { useEvent, useKey, tabId } from './api'
import { fmtTime } from './catalog'
import { itemSupportsDirectPlay, browserSupportsHEVCFor, diagnostics, copyTextReliable } from './media'
import { useSubtitles } from './subtitles'
import Timeline from './Timeline'
import Icon from './Icon'
const qualities = {
  original: '原画',
  '1080p_12m': '1080p · 12 Mbps',
  '1080p_6m': '1080p · 6 Mbps',
  '720p_3m': '720p · 3 Mbps',
  '480p_1.5m': '480p · 1.5 Mbps',
}
const sizes = { sm: '小', md: '中', lg: '大' }
function preference(key, value) {
  try {
    localStorage.setItem('lumina.web.' + key, String(value))
  } catch {}
}
function read(key, fallback) {
  try {
    return localStorage.getItem('lumina.web.' + key) ?? fallback
  } catch {
    return fallback
  }
}
function startPosition(item, start) {
  return Math.max(0, Number.isFinite(start) ? start : item.isInProgress ? item.playbackPosition || 0 : 0)
}

export default function Player({
  playing: { item, start },
  api,
  player,
  showCast,
  canCast,
  play,
  back,
  lib,
}) {
  const video = useRef(),
    stage = useRef(),
    [sid] = useState(tabId)
  const [stream, setStream] = useState(() => ({
    from: startPosition(item, start),
    quality: 'original',
    fallback: false,
    revision: 0,
  }))
  const { from, quality, fallback, revision } = stream
  const direct = quality === 'original' && !fallback && itemSupportsDirectPlay(item)
  const offset = direct ? 0 : from
  const [status, setStatus] = useState('loading'),
    [paused, pause] = useState(true)
  const [time, setTime] = useState(from),
    [buffered, buffer] = useState(0)
  const [speed, setSpeed] = useState(() =>
      [0.75, 1, 1.25, 1.5, 2].includes(+read('speed', 1)) ? +read('speed', 1) : 1,
    ),
    [size, setSize] = useState(() => read('subSize', 'md'))
  const [volume, setVolume] = useState(() => Math.min(1, Math.max(0, Number(read('volume', 1)) || 0))),
    [muted, setMute] = useState(() => read('muted', '0') === '1')
  const [menu, context] = useState(null),
    [stats, showStats] = useState(false),
    [hud, show] = useState(true),
    [osd, message] = useState('')
  const timers = useRef({}),
    pending = useRef(null),
    touch = useRef({}),
    hold = useRef(false)
  const position = () => offset + (video.current?.currentTime || 0)
  const duration =
    item.duration > 1 ? item.duration : Number.isFinite(video.current?.duration) ? video.current.duration : 0
  const subtitles = useSubtitles({ api, item, video, sid, direct, offset, revision })
  const next = useMemo(() => {
    if (!item.seriesKey) return null
    const episodes = lib.series.find((s) => s.id === item.seriesKey)?.episodes || []
    const index = episodes.findIndex((e) => e.id === item.id)
    if (index < 0) return null
    return episodes.find((e, i) => i > index && !e.isDownloading && !e.isTempDownload)
  }, [lib.series, item])
  const [backdrop, setBackdrop] = useState('')
  function after(key, fn, ms) {
    clearTimeout(timers.current[key])
    timers.current[key] = setTimeout(fn, ms)
  }
  function notify(text) {
    message(text)
    after('message', () => message(''), 1100)
  }
  function reveal() {
    if (!hud) update()
    show(true)
    after(
      'hide',
      () => {
        if (!hold.current && !video.current?.paused && !document.activeElement?.matches('.hud-select'))
          show(false)
      },
      2800,
    )
  }
  function restart(target, changes = {}) {
    clearTimeout(timers.current.seek)
    pending.current = null
    setStream((old) => ({ ...old, from: target, ...changes, revision: old.revision + 1 }))
  }
  const last = useRef(-1)
  const report = useEvent((keepalive = false) => {
    const pos = position()
    if (!Number.isFinite(pos) || pos < 2 || Math.abs(last.current - pos) < 0.2) return
    last.current = pos
    api.playback(item, 'progress', { position: pos, duration }, keepalive).catch(() => {})
  })
  const resume = useEvent(() => {
    const v = video.current
    v.play().catch((e) => {
      if (e.name === 'NotAllowedError' && v.isConnected) setStatus('autoplay')
    })
  })
  useLayoutEffect(() => {
    const v = video.current
    player.current = { video: v, position, flush: report }
    const q = new URLSearchParams()
    if (!direct) {
      q.set('ss', from.toFixed(1))
      q.set('q', fallback && quality === 'original' ? 'auto' : quality)
      q.set('sid', sid)
      if (!fallback && browserSupportsHEVCFor(item)) q.set('hevc', '1')
    }
    if (api.token) q.set('pt', api.token)
    const loaded = () => {
      if (direct && from > 0.5)
        v.currentTime = Number.isFinite(v.duration) ? Math.min(from, Math.max(0, v.duration - 1)) : from
    }
    v.addEventListener('loadedmetadata', loaded, { once: true })
    setStatus('loading')
    setTime(from)
    buffer(0)
    const query = q.toString()
    v.src = api.prefix + (direct ? '/direct/' : '/transcode/') + item.id + '.mp4' + (query ? '?' + query : '')
    v.defaultPlaybackRate = speed
    v.playbackRate = speed
    v.volume = volume
    v.muted = muted
    resume()
    return () => {
      v.removeEventListener('loadedmetadata', loaded)
      player.current = null
    }
  }, [stream])
  useLayoutEffect(() => {
    const v = video.current
    const save = () => report(true)
    window.addEventListener('pagehide', save)
    const timer = setInterval(() => {
      if (!v.paused) report()
    }, 25000)
    return () => {
      if (!api.controller.signal.aborted) save()
      clearInterval(timer)
      Object.values(timers.current).forEach(clearTimeout)
      window.removeEventListener('pagehide', save)
      v.pause()
      v.removeAttribute('src')
      v.load()
    }
  }, [])
  function update() {
    const v = video.current
    if (!v || pending.current !== null) return
    setTime(position())
    const ranges = v.buffered
    buffer(ranges.length ? offset + ranges.end(ranges.length - 1) : 0)
  }
  function seek(value, immediate = false, preview = '') {
    const target = Math.max(0, Math.min(value, duration ? duration - 0.5 : value))
    const v = video.current,
      relative = target - offset
    let local = direct
    for (let i = 0; i < v.buffered.length; i++)
      if (relative >= v.buffered.start(i) && relative < v.buffered.end(i) - 0.35) local = true
    clearTimeout(timers.current.seek)
    pending.current = null
    if (local) v.currentTime = relative
    else if (immediate) {
      setBackdrop(preview)
      restart(target)
    } else {
      pending.current = target
      after('seek', () => restart(target), 200)
    }
    setTime(target)
    reveal()
  }
  function skip(n) {
    seek((pending.current ?? position()) + n)
    notify(n > 0 ? '快进 10 秒' : '快退 10 秒')
  }
  function toggle() {
    video.current.paused ? resume() : video.current.pause()
    reveal()
  }
  function audio(value, mute) {
    const v = video.current
    v.volume = Math.min(1, Math.max(0, value))
    v.muted = mute || !v.volume
    setVolume(v.volume)
    setMute(v.muted)
    preference('volume', v.volume)
    preference('muted', +v.muted)
    notify(v.muted ? '已静音' : '音量 ' + Math.round(v.volume * 100) + '%')
    reveal()
  }
  function fullscreen() {
    const el = stage.current
    if (document.fullscreenElement || document.webkitFullscreenElement)
      (document.exitFullscreen || document.webkitExitFullscreen)?.call(document)
    else if (el.requestFullscreen)
      el.requestFullscreen().catch(() => video.current?.webkitEnterFullscreen?.())
    else if (el.webkitRequestFullscreen) el.webkitRequestFullscreen()
    else video.current.webkitEnterFullscreen?.()
  }
  function changeSize(value) {
    setSize(value)
    preference('subSize', value)
  }
  useKey((e) => {
    if (document.querySelector('dialog[open]')) return
    if (e.key === 'Escape') {
      if (menu) context(null)
      else if (stats) showStats(false)
      else back()
      return
    }
    if (e.target.matches?.('input,textarea,select') || e.metaKey || e.ctrlKey || e.altKey) return
    const action = {
      Space: toggle,
      ArrowLeft: () => skip(-10),
      ArrowRight: () => skip(10),
      ArrowUp: () => audio(volume + 0.1, false),
      ArrowDown: () => audio(volume - 0.1, false),
      KeyF: fullscreen,
      KeyM: () => audio(volume || 0.5, !muted),
      KeyI: () => showStats(!stats),
    }[e.code]
    if (action) {
      e.preventDefault()
      action()
    }
  })
  function tap(e) {
    const now = Date.now(),
      side = e.clientX / stage.current.clientWidth
    const sign = side < 0.35 ? -1 : side > 0.65 ? 1 : 0
    if (e.pointerType === 'touch' && sign && sign === touch.current.sign && now - touch.current.at < 290) {
      clearTimeout(timers.current.tap)
      skip(10 * sign)
      touch.current = { at: now, mobile: true }
      return
    }
    touch.current = { sign, at: now, mobile: e.pointerType === 'touch' }
    if (!hud && e.pointerType === 'touch') {
      reveal()
      return
    }
    after('tap', toggle, 250)
  }
  const diag = useMemo(
    () => diagnostics(item, stats || menu ? video.current : null, quality, fallback, qualities[quality]),
    [item, quality, fallback, stats, menu, stats ? Math.floor(time) : 0],
  )
  const rows =
    stats || menu
      ? [
          ['播放链路', diag.label],
          ['触发原因', diag.reason],
          ['源文件', diag.srcRes + ' · ' + diag.sourceCodec],
          ['实际输出', diag.outRes + ' · ' + diag.qualityLabel],
          ['音轨信息', diag.audioCodec],
          ['丢帧统计', diag.dropped],
          ['已缓冲', diag.bufAhead.toFixed(1) + 's'],
          ['来源协议', diag.protocol],
          ['浏览器 HEVC', diag.hevcSupport],
        ]
      : []
  function copy() {
    copyTextReliable(rows.map((r) => r.join('  ')).join('\n')).then((ok) =>
      notify(ok ? '已复制' : '复制失败'),
    )
  }
  function mediaError() {
    const code = video.current?.error?.code
    if (!fallback && quality === 'original' && [3, 4].includes(code) && (direct || diag?.mode === 'remux'))
      restart(position(), { fallback: true })
    else setStatus('error')
  }
  const hudProps = {
    onPointerEnter: (e) => {
      if (e.pointerType === 'mouse') hold.current = true
    },
    onPointerLeave: () => {
      hold.current = false
      reveal()
    },
  }
  return (
    <div className="player-overlay open" id="playerOverlay">
      <div
        ref={stage}
        id="playerStage"
        className={'player-stage' + (!hud && !paused && !menu ? ' hud-hidden' : '')}
        onMouseMove={reveal}
        onContextMenu={(e) => {
          e.preventDefault()
          context({
            left: Math.max(4, Math.min(innerWidth - 220, e.clientX)),
            top: Math.max(4, Math.min(innerHeight - 255, e.clientY)),
          })
        }}
        onClick={() => context(null)}
      >
        <video
          ref={video}
          id="videoEl"
          className={'sub-' + size}
          playsInline
          crossOrigin="anonymous"
          onPlaying={() => {
            setStatus('')
            setBackdrop('')
            pause(false)
            reveal()
          }}
          onPause={() => {
            pause(true)
            update()
            report()
          }}
          onError={mediaError}
          onTimeUpdate={hud || paused || stats ? update : undefined}
          onProgress={hud || paused || stats ? update : undefined}
          onSeeked={() => {
            update()
            subtitles.seeked()
            report()
          }}
          onWaiting={() => setStatus('loading')}
          onEnded={() => report()}
          onPointerUp={(e) => {
            if (!menu && e.button === 0) tap(e)
          }}
          onDoubleClick={() => {
            if (Date.now() - touch.current.at < 350 && touch.current.mobile) return
            clearTimeout(timers.current.tap)
            fullscreen()
          }}
        />
        {status === 'loading' && backdrop && (
          <img className="seek-blur-backdrop show" src={backdrop} alt="" />
        )}
        <div className={'web-osd' + (osd ? ' show' : '')}>{osd}</div>
        {status === 'loading' && (
          <div className="player-loading show">
            <div className="spinner" />
            正在加载…
          </div>
        )}
        {status === 'autoplay' && (
          <div className="autoplay-gate show" onClick={resume}>
            <button className="autoplay-play-btn">▶ 开始播放</button>
          </div>
        )}
        {status === 'error' && (
          <div className="player-error-gate show">
            <div className="player-error-card">
              视频播放失败，请检查文件、网络或 Mac 服务
              <div className="btn-row">
                <button className="btn-primary" onClick={() => restart(position())}>
                  重试
                </button>
                <button className="btn-secondary" onClick={back}>
                  返回
                </button>
              </div>
            </div>
          </div>
        )}
        <div className="player-hud-top" {...hudProps}>
          <button id="closePlayerBtn" className="back-btn" onClick={back}>
            ← 返回
          </button>
          <div className="player-title-wrap">
            <div className="player-title-row">
              <div className="player-title">
                {item.title} {item.episodeCode}
              </div>
              <button
                id="playModeBadge"
                className={'play-mode-pill ' + diag?.mode}
                title={diag?.reason}
                onClick={() => showStats(!stats)}
              >
                <span className="mode-dot" />
                {diag?.label}
              </button>
            </div>
            <div className="player-subtitle">
              {[
                item.sourceKind,
                item.resolutionBadge,
                item.videoCodec,
                item.audioCodec,
                item.formattedFileSize,
              ]
                .filter(Boolean)
                .join(' · ')}
            </div>
          </div>
          <select
            className="hud-select"
            id="qualitySelect"
            title="画质"
            value={quality}
            onChange={(e) => restart(position(), { quality: e.target.value })}
          >
            {Object.entries(qualities).map(([v, label]) => (
              <option key={v} value={v}>
                {label}
              </option>
            ))}
          </select>
          <select
            className="hud-select"
            id="subtitleSelect"
            title="字幕"
            value={subtitles.selected}
            onChange={(e) => subtitles.change(+e.target.value)}
          >
            <option value="-1">字幕：关闭</option>
            {subtitles.list.map((s) => (
              <option key={s.index} value={s.index}>
                {s.label}
              </option>
            ))}
          </select>
          {subtitles.selected >= 0 && (
            <select
              className="hud-select"
              id="subSizeSelect"
              title="字幕字号"
              value={size}
              onChange={(e) => changeSize(e.target.value)}
            >
              {Object.entries(sizes).map(([v, label]) => (
                <option key={v} value={v}>
                  字号：{label}
                </option>
              ))}
            </select>
          )}
          <select
            className="hud-select"
            id="speedSelect"
            title="倍速"
            value={speed}
            onChange={(e) => {
              const rate = +e.target.value
              video.current.playbackRate = rate
              setSpeed(rate)
              preference('speed', rate)
            }}
          >
            {[0.75, 1, 1.25, 1.5, 2].map((n) => (
              <option key={n} value={n}>
                {n}x
              </option>
            ))}
          </select>
          {canCast && (
            <button
              className="hud-icon-btn"
              id="playerCastBtn"
              aria-label="投屏"
              onClick={() => showCast(item)}
            >
              <Icon name="playerCastBtn" />
            </button>
          )}
          <button
            className="hud-icon-btn"
            id="playerStatsBtn"
            aria-label="播放统计"
            onClick={() => showStats(!stats)}
          >
            <Icon name="playerStatsBtn" />
          </button>
        </div>
        {stats && (
          <div className="web-stats-panel open">
            <div className="ws-head">
              播放统计与排查
              <button className="ws-icon-btn" onClick={copy}>
                复制
              </button>
              <button className="ws-icon-btn" onClick={() => showStats(false)}>
                ✕
              </button>
            </div>
            <div className="ws-body">
              {rows.map(([k, v]) => (
                <div className="ws-row" key={k}>
                  <span className="ws-k">{k}</span>
                  <span className="ws-v">{v}</span>
                </div>
              ))}
            </div>
          </div>
        )}
        {menu && (
          <div className="web-player-menu open" style={menu}>
            {[
              ['播放统计', () => showStats(!stats)],
              ['复制诊断信息', copy],
              [
                fallback ? '恢复自动画质' : '强制 H.264 转码',
                () => restart(position(), { fallback: !fallback }),
              ],
              ['字幕大小：' + sizes[size], () => changeSize({ sm: 'md', md: 'lg', lg: 'sm' }[size])],
              [muted ? '取消静音' : '静音', () => audio(volume || 0.5, !muted)],
              ['全屏', fullscreen],
            ].map(([k, f]) => (
              <button className="card-menu-item" key={k} onClick={f}>
                {k}
              </button>
            ))}
          </div>
        )}
        <div className="player-hud-bottom" {...hudProps}>
          <Timeline
            {...{ item, api, time, duration, buffered, seek }}
            keep={(v) => {
              hold.current = v
              reveal()
            }}
          />
          <div className="controls-row">
            <div className="ctrl-group">
              <button
                className="ctrl-icon-btn play-main"
                id="playPauseBtn"
                aria-label="播放或暂停"
                onClick={toggle}
              >
                <Icon name={paused ? 'play' : 'playPauseBtn'} />
              </button>
              <button className="ctrl-icon-btn" id="back10Btn" aria-label="快退" onClick={() => skip(-10)}>
                <Icon name="back10Btn" />
              </button>
              <button className="ctrl-icon-btn" id="fwd10Btn" aria-label="快进" onClick={() => skip(10)}>
                <Icon name="fwd10Btn" />
              </button>
              <div className="vol-wrap">
                <button
                  className="ctrl-icon-btn"
                  id="muteBtn"
                  aria-label="静音"
                  onClick={() => audio(volume || 0.5, !muted)}
                >
                  <Icon name={muted ? 'mute' : 'muteBtn'} />
                </button>
                <input
                  id="volSlider"
                  className="vol-slider"
                  aria-label="音量"
                  type="range"
                  min="0"
                  max="1"
                  step=".05"
                  value={muted ? 0 : volume}
                  onChange={(e) => audio(+e.target.value, false)}
                />
              </div>
              <span className="time-label">
                <span id="timeCur">{fmtTime(time)}</span> / <span id="timeDur">{fmtTime(duration)}</span>
              </span>
            </div>
            <div className="ctrl-group">
              {next && (
                <button
                  className="ctrl-icon-btn"
                  id="nextEpBtn"
                  aria-label="下一集"
                  onClick={() => {
                    report()
                    play(next)
                  }}
                >
                  <Icon name="nextEpBtn" />
                </button>
              )}
              <button className="ctrl-icon-btn" id="fsBtn" aria-label="全屏" onClick={fullscreen}>
                <Icon name="fsBtn" />
              </button>
            </div>
          </div>
        </div>
      </div>
    </div>
  )
}
