import { useEffect, useRef, useState } from 'react'
export function normLang(tag) {
  const code = String(tag || '')
    .toLowerCase()
    .split(/[-_]/)[0]
  return { chi: 'zh', zho: 'zh', chs: 'zh', cht: 'zh', eng: 'en', jpn: 'ja', kor: 'ko' }[code] || code
}
function parseVTTTimestampSec(token) {
  const clean = String(token || '')
    .trim()
    .replace(',', '.')
  const parts = clean.split(':')
  if (parts.length === 3) {
    const h = Number(parts[0]),
      m = Number(parts[1]),
      s = Number(parts[2])
    return Number.isFinite(h) && Number.isFinite(m) && Number.isFinite(s) ? h * 3600 + m * 60 + s : null
  }
  if (parts.length === 2) {
    const m = Number(parts[0]),
      s = Number(parts[1])
    return Number.isFinite(m) && Number.isFinite(s) ? m * 60 + s : null
  }
  return null
}

function appendVTTCueBlock(textTrack, rawBlock, shift) {
  const trimmed = rawBlock.trim()
  if (
    !trimmed ||
    trimmed.startsWith('WEBVTT') ||
    trimmed.startsWith('NOTE') ||
    trimmed.startsWith('STYLE') ||
    trimmed.startsWith('REGION')
  )
    return
  const lines = trimmed.split('\n')
  const arrowIdx = lines.findIndex((l) => l.includes('-->'))
  if (arrowIdx < 0) return
  const parts = lines[arrowIdx].split('-->')
  if (parts.length !== 2) return
  const start = parseVTTTimestampSec(parts[0])
  const endToken = parts[1].trim().split(/\s+/)[0]
  const end = parseVTTTimestampSec(endToken)
  if (start === null || end === null || end <= start) return
  const body = lines
    .slice(arrowIdx + 1)
    .join('\n')
    .trim()
  if (!body) return
  try {
    const CueCtor = window.VTTCue || window.TextTrackCue
    if (CueCtor) textTrack.addCue(shift(new CueCtor(start, end, body)))
  } catch {}
}

function clear(track) {
  track.mode = 'hidden'
  while (track.cues?.length) track.removeCue(track.cues[0])
  track.mode = 'disabled'
}

// Streaming cues use the source timeline for direct playback, and a
// segment-relative timeline after a transcoder restart.
export function useSubtitles({ api, item, video, sid, direct, offset, revision }) {
  const [list, setList] = useState([]),
    [selected, setSelected] = useState(-1)
  const [seek, setSeek] = useState(0)
  const trackRef = useRef()
  const current = useRef(null)
  const original = useRef(new WeakMap())
  const delayRef = useRef(0)
  const [delay, setDelay] = useState(0)
  // Keep automatic cues above the transport row. Authored positions are preserved.
  const automatic = useRef(new WeakSet())
  const portrait = useRef(null)
  function place(cue) {
    if (cue.line === 'auto') automatic.current.add(cue)
    if (!automatic.current.has(cue)) return
    const tall = portrait.current?.matches
    cue.snapToLines = !tall
    cue.lineAlign = tall ? 'end' : 'start'
    cue.line = tall ? 68 : 'auto'
  }
  useEffect(() => {
    const query = window.matchMedia('(max-width: 900px) and (orientation: portrait)')
    portrait.current = query
    const update = () => Array.from(current.current?.cues || []).forEach(place)
    query.addEventListener('change', update)
    return () => query.removeEventListener('change', update)
  }, [])
  function shift(cue) {
    place(cue)
    if (!original.current.has(cue)) original.current.set(cue, [cue.startTime, cue.endTime])
    const [start, end] = original.current.get(cue)
    cue.startTime = start + delayRef.current
    cue.endTime = end + delayRef.current
    return cue
  }
  function adjust(seconds) {
    delayRef.current = Math.max(-30, Math.min(30, Math.round(seconds * 10) / 10))
    setDelay(delayRef.current)
    // Snapshot first: changing timestamps reorders the live cue list.
    Array.from(current.current?.cues || []).forEach(shift)
  }
  useEffect(() => {
    const c = new AbortController()
    api
      .request('/subtitles/' + item.id, undefined, c.signal)
      .then((data) => {
        if (c.signal.aborted) return
        const tracks = data.subtitles || []
        setList(tracks)
        let off = false,
          language = 'zh'
        try {
          if (!api.token) language = localStorage.getItem('lumina.web.subLang') || 'zh'
          off = !api.token && localStorage.getItem('lumina.web.subOff') === '1'
        } catch {}
        if (tracks.length && !off)
          setSelected(
            (
              tracks.find((t) => t.language === language) ||
              tracks.find((t) => normLang(t.language) === normLang(language)) ||
              tracks[0]
            ).index,
          )
      })
      .catch(() => {})
    return () => c.abort()
  }, [api, item.id])
  const sub = list.find((t) => t.index === selected)
  useEffect(() => {
    if (!sub) return
    const el = video.current
    const url = new URL(sub.url, location.origin)
    if (url.origin !== location.origin) return
    if (!sub.embedded) {
      if (offset > 0.1) url.searchParams.set('offset', offset)
      const node = document.createElement('track')
      node.kind = 'subtitles'
      node.label = sub.label
      node.srclang = sub.language || 'zh'
      node.src = url.href
      node.default = true
      node.onload = () => {
        if (node.isConnected) Array.from(node.track.cues || []).forEach(shift)
      }
      el.appendChild(node)
      current.current = node.track
      node.track.mode = 'showing'
      return () => {
        current.current = null
        node.onload = null
        node.track.mode = 'disabled'
        node.remove()
      }
    }
    const ctrl = new AbortController()
    const track = (trackRef.current ??= el.addTextTrack('subtitles', 'Lumina'))
    current.current = track
    track.mode = 'showing'
    const start = direct ? el.currentTime : offset
    url.searchParams.set('live', '1')
    url.searchParams.set('sid', sid)
    if (direct) url.searchParams.set('copyts', '1')
    if (start > 0.5) url.searchParams.set('offset', start.toFixed(2))
    async function read() {
      const res = await fetch(url, { headers: api.headers, signal: ctrl.signal })
      if (!res.ok || !res.body) return
      const reader = res.body.getReader(),
        decoder = new TextDecoder()
      let buffer = ''
      for (;;) {
        const { value, done } = await reader.read()
        if (ctrl.signal.aborted) return
        buffer += decoder.decode(value, { stream: !done })
        const blocks = buffer.split(/\r?\n\r?\n/)
        buffer = done ? '' : blocks.pop()
        for (const block of blocks) appendVTTCueBlock(track, block.replace(/\r/g, ''), shift)
        if (done) break
      }
    }
    read().catch(() => {})
    return () => {
      ctrl.abort()
      current.current = null
      clear(track)
    }
  }, [api, video, sub, sid, direct, offset, revision, seek])
  return {
    list,
    delay,
    adjust,
    selected,
    change(index) {
      setSelected(index)
      try {
        const language = list.find((t) => t.index === index)?.language
        if (language && language !== 'und' && !api.token) localStorage.setItem('lumina.web.subLang', language)
        if (!api.token) localStorage.setItem('lumina.web.subOff', index < 0 ? '1' : '0')
      } catch {}
    },
    seeked() {
      if (direct && sub?.embedded) setSeek((n) => n + 1)
    },
  }
}
