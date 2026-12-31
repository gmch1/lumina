import { useRef, useLayoutEffect, useMemo, useState } from 'react'
import { useEvent, useKey, tabId } from './api'
import { fmtTime } from './catalog'
import { itemSupportsDirectPlay, browserSupportsHEVCFor, diagnostics, copyTextReliable } from './media'
import { useSubtitles, normLang } from './subtitles'
import Timeline from './Timeline'
import Icon from './Icon'
const retryDelays = [700, 1600, 3200]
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

export default function Player(props) {
  const [auto, setAuto] = useState(() => read('autoNext', '0') === '1')
  const [crop, setCrop] = useState(() => read('crop', '0') === '1')
  return (
    <div className="player-overlay open" id="playerOverlay">
      <Session key={props.playing.item.id} {...props} {...{ auto, setAuto, crop, setCrop }} />
    </div>
  )
}
function Session({
  toast,
  auto,
  setAuto,
  crop,
  setCrop,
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
    audioIndex: -1,
    quality: 'original',
    fallback: false,
    revision: 0,
  }))
  const { from, quality, fallback, revision } = stream
  const direct = stream.audioIndex < 0 && quality === 'original' && !fallback && itemSupportsDirectPlay(item)
  const offset = direct ? 0 : from
  const retries = useRef(0),
    probe = useRef(null),
    wantsPlay = useRef(true)
  const [failure, setFailure] = useState(null)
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
    hold = useRef(false),
    appliedFrom = useRef(false)
  const position = () => (direct && !appliedFrom.current ? from : offset + (video.current?.currentTime || 0))
  const duration =
    item.duration > 1 ? item.duration : Number.isFinite(video.current?.duration) ? video.current.duration : 0
  const subtitles = useSubtitles({ api, item, video, sid, direct, offset, revision })
  const [panel, setPanel] = useState(false)
  const [audioTracks, setAudioTracks] = useState(null)
  const [audioFailed, setAudioFailed] = useState(false)
  const [wantAudio, setWantAudio] = useState(() => Boolean(!api.token && read('audioLanguage', '')))
  const preferredAudio = useRef(api.token ? '' : read('audioLanguage', ''))
  const currentPos = useEvent(() => pending.current ?? position())
  useLayoutEffect(() => {
    if (panel && (audioTracks === null || audioFailed)) {
      setAudioFailed(false)
      setWantAudio(true)
    }
  }, [panel, audioTracks, audioFailed])
  useLayoutEffect(() => {
    if (!wantAudio || audioTracks !== null) return
    const controller = new AbortController()
    api
      .request('/audio-tracks/' + item.id, undefined, controller.signal)
      .then((data) => {
        if (controller.signal.aborted) return
        const tracks = data.tracks || []
        setAudioTracks(tracks)
        setAudioFailed(false)
        const pref = preferredAudio.current.toLowerCase()
        const match = pref && tracks.find((t) => t.language && normLang(t.language) === normLang(pref))
        if (match && match.index > 0 && !interacted.current)
          restart(currentPos(), { audioIndex: match.index }, true)
      })
      .catch(() => {
        if (!controller.signal.aborted) {
          setAudioFailed(true)
          setWantAudio(false)
        }
      })
    return () => controller.abort()
  }, [api, item.id, wantAudio, audioTracks])
  const gesture = useRef()
  const episodes = useMemo(
    () => lib.series.find((s) => s.id === item.seriesKey)?.episodes || [],
    [lib.series, item.seriesKey],
  )
  const next = useMemo(() => {
    if (!item.seriesKey) return null
    const index = episodes.findIndex((e) => e.id === item.id)
    if (index < 0) return null
    return episodes.find((e, i) => i > index && !e.isDownloading && !e.isTempDownload)
  }, [episodes, item])
  const [firstFrameMs, setFirstFrameMs] = useState(null)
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
  function cancelRecovery() {
    clearTimeout(timers.current.retry)
    clearTimeout(timers.current.stable)
    probe.current?.abort()
    probe.current = null
  }
  function restart(target, changes = {}, automatic = false) {
    cancelRecovery()
    if (!automatic) {
      retries.current = 0
      if (superseded.current) acquireProgress()
    }
    const autoplay = !automatic || wantsPlay.current
    clearTimeout(timers.current.seek)
    pending.current = null
    setStream((old) => ({ ...old, from: target, ...changes, autoplay, revision: old.revision + 1 }))
  }
  const claim = useRef(null),
    claimID = useRef(sid),
    sessionAbort = useRef(null),
    mounted = useRef(true)
  const sequence = useRef(0)
  const superseded = useRef(false)
  function acquireProgress(retry = false) {
    superseded.current = false
    if (!lib.progressSessions) return
    if (!retry) {
      claimID.current = tabId()
      last.current = -1
      flushed.current = -1
    }
    sessionAbort.current?.abort()
    const c = new AbortController()
    sessionAbort.current = c
    const timeout = setTimeout(() => c.abort(), 6000)
    const result = api
      .request(
        '/items/' + item.id + '/session',
        {
          fingerprint: item.fingerprint,
          request: claimID.current,
          retry,
        },
        c.signal,
      )
      .catch(() => {
        if (claim.current === result) claim.current = null
        return null
      })
      .finally(() => {
        clearTimeout(timeout)
      })
    claim.current = result
    return result
  }
  const interacted = useRef(false)
  useLayoutEffect(() => {
    mounted.current = true
    let active = true
    acquireProgress()?.then((owner) => {
      if (
        !active ||
        !wantsPlay.current ||
        !Number.isFinite(owner?.resume) ||
        start != null ||
        interacted.current ||
        pending.current !== null ||
        Math.abs(owner.resume - from) < 2 ||
        Math.abs(currentPos() - from) > 3
      )
        return
      restart(owner.resume, {}, true)
    })
    return () => {
      active = false
      mounted.current = false
      sessionAbort.current?.abort()
    }
  }, [])
  const last = useRef(-1),
    acknowledged = useRef(0),
    flushed = useRef(-1)
  const report = useEvent((keepalive = false, retried = false) => {
    const pos = position()
    if (!Number.isFinite(pos) || pos < 2) return
    if (superseded.current) return
    if (
      Math.abs(last.current - pos) < 0.2 &&
      !(
        keepalive &&
        lib.progressSessions &&
        acknowledged.current < sequence.current &&
        Math.abs(flushed.current - pos) >= 0.2
      )
    )
      return
    if (keepalive) flushed.current = pos
    last.current = pos
    if (!keepalive && lib.progressSessions && !claim.current) acquireProgress(true)
    const number = ++sequence.current
    const session = claim.current
    const instant = keepalive && lib.progressSessions
    api
      .playback(
        item,
        'progress',
        { position: pos, duration, sequence: number, request: instant ? claimID.current : undefined },
        keepalive,
        instant ? null : session,
      )
      .then((result) => {
        acknowledged.current = Math.max(acknowledged.current, number)
        if (result.expired && claim.current === session) {
          claim.current = null
          last.current = -1
          if (!keepalive && !retried && mounted.current) report(false, true)
          return
        }
        if (result.superseded && claim.current === session && !superseded.current) {
          superseded.current = true
          if (mounted.current) toast('其他设备已接管进度，本次播放不再覆盖记录')
        }
      })
      .catch(() => {
        if (last.current === pos) last.current = -1
        if (mounted.current) toast('观看进度未同步，请检查 Mac 连接', true)
      })
  })
  const resume = useEvent((userInitiated = false) => {
    const v = video.current
    if (userInitiated && superseded.current) acquireProgress()
    wantsPlay.current = true
    v.play().catch((e) => {
      if (e.name === 'NotAllowedError' && v.isConnected) setStatus('autoplay')
    })
  })
  useLayoutEffect(() => {
    const v = video.current
    player.current = {
      video: v,
      position: currentPos,
      flush: report,
      handoff() {
        wantsPlay.current = false
        superseded.current = true
        cancelRecovery()
        clearTimeout(timers.current.seek)
        pending.current = null
        v.pause()
        pause(true)
        setStatus('')
      },
    }
    const q = new URLSearchParams()
    if (!direct) {
      q.set('ss', from.toFixed(1))
      q.set('q', fallback && quality === 'original' ? 'auto' : quality)
      q.set('sid', sid)
      if (stream.audioIndex >= 0) q.set('audio', stream.audioIndex)
      if (!fallback && browserSupportsHEVCFor(item)) q.set('hevc', '1')
    }
    if (api.token) q.set('pt', api.token)
    appliedFrom.current = false
    const loaded = () => {
      if (direct && from > 0.5)
        v.currentTime = Number.isFinite(v.duration) ? Math.min(from, Math.max(0, v.duration - 1)) : from
      appliedFrom.current = true
      // A paused reload may stop at metadata without canplay or seeked.
      if (!wantsPlay.current) setStatus((s) => (s === 'loading' ? '' : s))
    }
    v.addEventListener('loadedmetadata', loaded, { once: true })
    setStatus(stream.autoplay === false ? '' : 'loading')
    setTime(from)
    buffer(0)
    const query = q.toString()
    const loadStart = performance.now()
    setFirstFrameMs(null)
    v.src = api.prefix + (direct ? '/direct/' : '/transcode/') + item.id + '.mp4' + (query ? '?' + query : '')
    const frame = v.requestVideoFrameCallback?.(() => {
      setFirstFrameMs(Math.round(performance.now() - loadStart))
    })
    v.defaultPlaybackRate = speed
    v.playbackRate = speed
    v.volume = volume
    v.muted = muted
    wantsPlay.current = stream.autoplay !== false
    if (wantsPlay.current) resume()
    else pause(true)
    return () => {
      cancelRecovery()
      if (frame != null) v.cancelVideoFrameCallback(frame)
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
    }, 10000)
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
    interacted.current = true
    const target = Math.max(0, Math.min(value, duration ? duration - 0.5 : value))
    const v = video.current,
      relative = target - offset
    const failed = !!v.error || status === 'retry' || status === 'error'
    if (failed) cancelRecovery()
    let local = false
    for (let i = 0; i < v.buffered.length; i++)
      if (relative >= v.buffered.start(i) && relative < v.buffered.end(i) - 0.35) local = true
    clearTimeout(timers.current.seek)
    pending.current = null
    const commit = () => {
      pending.current = null
      if (!failed && (direct || local)) v.currentTime = relative
      else {
        setBackdrop(preview)
        restart(target)
      }
    }
    // Scrub releases and buffered jumps are immediate. Collapse repeated remote
    // skips so each key repeat doesn't start a fresh Range or transcode request.
    if ((!failed && local) || immediate) commit()
    else {
      pending.current = target
      after('seek', commit, direct ? 120 : 160)
    }
    setTime(target)
    reveal()
  }
  function skip(n) {
    seek(currentPos() + n)
    notify(n > 0 ? '快进 10 秒' : '快退 10 秒')
  }
  function toggle() {
    interacted.current = true
    if (video.current.error) {
      if (status === 'retry') {
        wantsPlay.current = !wantsPlay.current
        pause(!wantsPlay.current)
      } else restart(currentPos())
    } else if (video.current.paused) {
      resume(true)
    } else {
      wantsPlay.current = false
      video.current.pause()
    }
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
  async function fullscreen() {
    const el = stage.current.parentElement
    try {
      if (document.fullscreenElement || document.webkitFullscreenElement) {
        await (document.exitFullscreen || document.webkitExitFullscreen).call(document)
        return
      }
      const request = el.requestFullscreen || el.webkitRequestFullscreen
      if (!request) throw Error()
      await request.call(el)
      if (matchMedia('(pointer:coarse)').matches && video.current?.videoWidth > video.current?.videoHeight) {
        try {
          await screen.orientation?.lock?.('landscape')
        } catch {}
      }
    } catch {
      if (video.current?.webkitEnterFullscreen) video.current.webkitEnterFullscreen()
      else notify('浏览器不支持全屏')
    }
  }
  function startGesture(e) {
    if (menu || panel || !e.isPrimary || e.button !== 0) return
    const v = e.currentTarget
    v.setPointerCapture(e.pointerId)
    const g = (gesture.current = { x: e.clientX, y: e.clientY, at: currentPos(), rate: v.playbackRate })
    if (!v.paused)
      after(
        'boost',
        () => {
          if (gesture.current !== g) return
          g.fast = true
          v.playbackRate = 2
          notify('长按 2×')
        },
        450,
      )
  }
  function moveGesture(e) {
    const g = gesture.current
    if (!g || !e.isPrimary || g.fast) return
    const dx = e.clientX - g.x,
      dy = e.clientY - g.y
    if (Math.max(Math.abs(dx), Math.abs(dy)) < 10 && !g.moved) return
    clearTimeout(timers.current.boost)
    g.moved = true
    if (g.target === undefined && Math.abs(dy) > Math.abs(dx)) return
    if (!duration) return
    g.target = Math.max(
      0,
      Math.min(duration - 0.5, g.at + (dx / stage.current.clientWidth) * Math.min(duration, 180)),
    )
    notify(fmtTime(g.target) + ' / ' + fmtTime(duration))
  }
  function finishGesture(e, cancel = false) {
    if (!e.isPrimary) return
    const g = gesture.current
    if (!g) return
    gesture.current = null
    clearTimeout(timers.current.boost)
    if (g.fast) {
      e.currentTarget.playbackRate = g.rate
      message('')
      return
    }
    if (cancel) return
    if (g.target !== undefined) seek(g.target, true)
    else if (!g.moved) tap(e)
  }
  function chooseEpisode(ep) {
    if (ep.id !== item.id) {
      report()
      play(ep)
    }
    setPanel(false)
  }
  function changeSize(value) {
    setSize(value)
    preference('subSize', value)
  }
  useKey((e) => {
    if (document.querySelector('dialog[open]')) return
    if (e.key === 'Escape') {
      if (panel) setPanel(false)
      else if (menu) context(null)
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
    () =>
      diagnostics(
        item,
        stats || menu ? video.current : null,
        quality,
        fallback,
        qualities[quality],
        stream.audioIndex >= 0,
      ),
    [item, quality, fallback, stream.audioIndex, stats, menu, stats ? Math.floor(time) : 0],
  )
  const rows =
    stats || menu
      ? [
          ['标题', item.title],
          ['播放时间', fmtTime(currentPos()) + ' / ' + fmtTime(duration)],
          ['播放链路', diag.label],
          ['首帧耗时', firstFrameMs == null ? '—' : firstFrameMs + ' ms'],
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
  async function mediaError() {
    const v = video.current
    const code = v.error?.code
    if (!code || code === 1 || probe.current) return
    const target = currentPos()
    clearTimeout(timers.current.seek)
    clearTimeout(timers.current.stable)
    pending.current = target
    const fail = (text, offerCompatibility = false) => {
      setFailure({ text, offerCompatibility })
      setStatus('error')
    }
    const canConvert = !fallback && quality === 'original' && (direct || diag.mode === 'remux')
    if (code === 3) {
      if (canConvert) restart(target, { fallback: true }, true)
      else fail('视频解码失败，请尝试其他画质')
      return
    }

    // Browsers also use SRC_NOT_SUPPORTED for HTTP failures. Check the same
    // endpoint without starting a second playback or exposing session URLs.
    pause(!wantsPlay.current)
    setStatus('retry')
    const controller = new AbortController()
    probe.current = controller
    const timeout = setTimeout(() => controller.abort(), 3000)
    let http = 0
    try {
      http = await api.mediaStatus(v.src, controller.signal)
    } catch {
      // No response or timeout: use the bounded network retry path.
    } finally {
      clearTimeout(timeout)
    }
    if (probe.current !== controller || api.controller.signal.aborted) return
    if ([401, 403].includes(http)) return fail('无权访问，请检查媒体库权限')
    if ([404, 410].includes(http)) return fail('未找到文件，请刷新媒体库或检查存储设备')
    if (http >= 400 && http < 500 && ![408, 429].includes(http))
      return fail('无法读取视频，请刷新媒体库后重试')
    if (retries.current >= retryDelays.length) {
      // HEAD can succeed while the actual GET still fails. Do not launch
      // ffmpeg automatically without a decoder error.
      if (code === 4 && http >= 200 && http < 300 && canConvert)
        return fail('无法加载视频，请检查连接或尝试兼容播放', true)
      return fail('播放中断，请检查 Mac、媒体库和网络连接')
    }
    after('retry', () => restart(target, {}, true), retryDelays[retries.current++])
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
    <div
      ref={stage}
      onPointerDownCapture={() => {
        interacted.current = true
      }}
      onChangeCapture={() => {
        interacted.current = true
      }}
      id="playerStage"
      className={'player-stage' + (!hud && !paused && !menu && !panel ? ' hud-hidden' : '')}
      onMouseMove={reveal}
      onContextMenu={(e) => {
        e.preventDefault()
        if (gesture.current) return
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
        style={{ objectFit: crop ? 'cover' : 'contain' }}
        preload="auto"
        playsInline
        crossOrigin="anonymous"
        onPlay={() => {
          if (!wantsPlay.current && superseded.current) acquireProgress()
        }}
        onPlaying={() => {
          wantsPlay.current = true
          if (retries.current)
            after(
              'stable',
              () => {
                retries.current = 0
              },
              10000,
            )
          appliedFrom.current = true
          setStatus('')
          setBackdrop('')
          pause(false)
          reveal()
        }}
        onCanPlay={() => setStatus((s) => (s === 'loading' ? '' : s))}
        onPause={() => {
          clearTimeout(timers.current.stable)
          if (!video.current.error && video.current.readyState > 0) {
            wantsPlay.current = false
            interacted.current = true
          }
          pause(true)
          update()
          report()
        }}
        onError={mediaError}
        onTimeUpdate={hud || paused || stats ? update : undefined}
        onProgress={hud || paused || stats ? update : undefined}
        onSeeked={() => {
          setStatus((s) => (s === 'loading' ? '' : s))
          update()
          subtitles.seeked()
          report()
        }}
        onWaiting={() => {
          if (!wantsPlay.current) return
          clearTimeout(timers.current.stable)
          setStatus((s) => (s ? s : 'loading'))
        }}
        onEnded={() => {
          report()
          if (pending.current === null && auto && next) chooseEpisode(next)
        }}
        onPointerDown={startGesture}
        onPointerMove={moveGesture}
        onPointerUp={finishGesture}
        onPointerCancel={(e) => finishGesture(e, true)}
        onLostPointerCapture={(e) => finishGesture(e, true)}
        onDoubleClick={() => {
          if (Date.now() - touch.current.at < 350 && touch.current.mobile) return
          clearTimeout(timers.current.tap)
          fullscreen()
        }}
      />
      {status === 'loading' && backdrop && <img className="seek-blur-backdrop show" src={backdrop} alt="" />}
      <div className={'web-osd' + (osd ? ' show' : '')}>{osd}</div>
      {(status === 'loading' || status === 'retry') && (
        <div className="player-loading show">
          <div className="spinner" />
          {status === 'retry' ? '连接中断，正在重试…' : '正在加载…'}
        </div>
      )}
      {status === 'autoplay' && (
        <div
          className="autoplay-gate show"
          onPointerDownCapture={(e) => e.stopPropagation()}
          onClick={() => resume(true)}
        >
          <button className="autoplay-play-btn">▶ 开始播放</button>
        </div>
      )}
      {status === 'error' && (
        <div className="player-error-gate show">
          <div className="player-error-card">
            {failure?.text}
            <div className="btn-row">
              {failure?.offerCompatibility && (
                <button className="btn-secondary" onClick={() => restart(currentPos(), { fallback: true })}>
                  兼容播放
                </button>
              )}
              <button className="btn-primary" onClick={() => restart(currentPos())}>
                重试
              </button>
              <button className="btn-secondary" onClick={back}>
                返回
              </button>
            </div>
          </div>
        </div>
      )}
      <div
        className="player-hud-top"
        {...hudProps}
        onChange={(e) => {
          if (e.target.tagName === 'SELECT') {
            e.target.blur()
            reveal()
          }
        }}
      >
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
            {[item.sourceKind, item.resolutionBadge, item.videoCodec, item.audioCodec, item.formattedFileSize]
              .filter(Boolean)
              .join(' · ')}
          </div>
        </div>
        <select
          className="hud-select"
          id="qualitySelect"
          title="画质"
          value={quality}
          onChange={(e) => restart(currentPos(), { quality: e.target.value })}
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
              () => restart(currentPos(), { fallback: !fallback }),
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
      {panel && (
        <aside className="play-options" aria-label="播放设置">
          <div className="section-head">
            <h2>播放设置</h2>
            <button onClick={() => setPanel(false)}>关闭</button>
          </div>
          <label>
            音轨
            <select
              id="audioSelect"
              className="hud-select"
              value={stream.audioIndex}
              disabled={!audioTracks?.length}
              onChange={(e) => {
                const audioIndex = Number(e.target.value)
                const language = audioTracks.find((t) => t.index === audioIndex)?.language
                if (!api.token) preference('audioLanguage', language && language !== 'und' ? language : '')
                restart(currentPos(), { audioIndex })
              }}
            >
              <option value="-1">
                {audioTracks === null
                  ? audioFailed
                    ? '读取失败，请重开设置重试'
                    : '正在读取…'
                  : audioTracks.length
                    ? '默认音轨'
                    : '没有可选音轨'}
              </option>
              {audioTracks?.map((t) => (
                <option key={t.index} value={t.index}>
                  {t.label}
                </option>
              ))}
            </select>
          </label>
          {stream.audioIndex >= 0 && <p>所选音轨由 Mac 转换后播放</p>}
          <button
            aria-pressed={crop}
            onClick={() => {
              preference('crop', crop ? '0' : '1')
              setCrop(!crop)
            }}
          >
            {crop ? '恢复完整画面' : '铺满屏幕（裁切边缘）'}
          </button>
          {subtitles.selected >= 0 && (
            <>
              <p>字幕偏移 {subtitles.delay.toFixed(1)} 秒</p>
              <div className="chips">
                <button onClick={() => subtitles.adjust(subtitles.delay - 0.5)}>提前 0.5 秒</button>
                <button onClick={() => subtitles.adjust(0)}>重置</button>
                <button onClick={() => subtitles.adjust(subtitles.delay + 0.5)}>延后 0.5 秒</button>
              </div>
            </>
          )}
          {!!episodes.length && (
            <>
              <label>
                <input
                  type="checkbox"
                  checked={auto}
                  onChange={(e) => {
                    setAuto(e.target.checked)
                    preference('autoNext', +e.target.checked)
                  }}
                />{' '}
                自动连播下一集
              </label>
              <h3>选集 · {episodes.length}</h3>
              {episodes.map((ep) => (
                <button
                  key={ep.id}
                  className="episode"
                  aria-current={ep.id === item.id}
                  disabled={ep.isDownloading || ep.isTempDownload}
                  onClick={() => chooseEpisode(ep)}
                >
                  {ep.episodeCode} {ep.title}
                </button>
              ))}
            </>
          )}
        </aside>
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
            <div className="transport" role="group" aria-label="播放控制">
              <button
                className="ctrl-icon-btn"
                id="back10Btn"
                aria-label="快退 10 秒"
                onClick={() => skip(-10)}
              >
                <Icon name="back10Btn" />
              </button>
              <button
                className="ctrl-icon-btn play-main"
                id="playPauseBtn"
                aria-label={paused ? '播放' : '暂停'}
                onClick={toggle}
              >
                <Icon name={paused ? 'play' : 'playPauseBtn'} />
              </button>
              <button
                className="ctrl-icon-btn"
                id="fwd10Btn"
                aria-label="快进 10 秒"
                onClick={() => skip(10)}
              >
                <Icon name="fwd10Btn" />
              </button>
            </div>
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
            <button id="playOptions" className="player-options-trigger" onClick={() => setPanel(!panel)}>
              {episodes.length ? '选集 / 设置' : '设置'}
            </button>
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
  )
}
