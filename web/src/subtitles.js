import { useEffect, useRef, useState } from 'react'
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

function appendVTTCueBlock(textTrack, rawBlock) {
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
    if (CueCtor) textTrack.addCue(new CueCtor(start, end, body))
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
  useEffect(() => {
    const c = new AbortController()
    api
      .request('/subtitles/' + item.id, undefined, c.signal)
      .then((data) => {
        if (c.signal.aborted) return
        const tracks = data.subtitles || []
        setList(tracks)
        let off = false
        try {
          off = localStorage.getItem('lumina.web.subOff') === '1'
        } catch {}
        if (tracks.length && !off) setSelected((tracks.find((t) => t.language === 'zh') || tracks[0]).index)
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
      el.appendChild(node)
      node.track.mode = 'showing'
      return () => {
        node.track.mode = 'disabled'
        node.remove()
      }
    }
    const ctrl = new AbortController()
    const track = (trackRef.current ??= el.addTextTrack('subtitles', 'Lumina'))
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
        for (const block of blocks) appendVTTCueBlock(track, block.replace(/\r/g, ''))
        if (done) break
      }
    }
    read().catch(() => {})
    return () => {
      ctrl.abort()
      clear(track)
    }
  }, [api, video, sub, sid, direct, offset, revision, seek])
  return {
    list,
    selected,
    change(index) {
      setSelected(index)
      try {
        localStorage.setItem('lumina.web.subOff', index < 0 ? '1' : '0')
      } catch {}
    },
    seeked() {
      if (direct && sub?.embedded) setSeek((n) => n + 1)
    },
  }
}
