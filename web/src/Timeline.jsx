import { useState, useRef, useEffect } from 'react'
import { fmtTime } from './catalog'

const previewBudget = 8 * 1024 * 1024

export default function Timeline({ api, item, time, duration, buffered, seek, keep }) {
  const [hover, point] = useState(null),
    [src, setSrc] = useState(''),
    [loaded, setLoaded] = useState(false)
  const dragging = useRef(false)
  const step = duration < 600 ? 5 : 10
  const bucket = hover ? Math.floor(hover.time / step) * step : null
  // A player owns its entire preview cache. Never retain private object URLs
  // across a title change, logout, or player close.
  const cache = useRef(new Map())
  const bytes = useRef(0)
  useEffect(
    () => () => {
      for (const { url } of cache.current.values()) URL.revokeObjectURL(url)
      bytes.current = 0
      cache.current.clear()
    },
    [],
  )
  useEffect(() => {
    setLoaded(false)
    if (bucket === null) {
      setSrc('')
      return
    }
    const urls = cache.current
    if (urls.has(bucket)) {
      const entry = urls.get(bucket)
      urls.delete(bucket)
      urls.set(bucket, entry)
      setSrc(entry.url)
      setLoaded(true)
      return
    }
    setSrc('')
    const c = new AbortController()
    const timer = setTimeout(async () => {
      try {
        const res = await fetch(api.prefix + '/preview/' + item.id + '?t=' + bucket, {
          headers: api.headers,
          signal: c.signal,
        })
        if (!res.ok) {
          if (!c.signal.aborted) setLoaded(true)
          return
        }
        if (Number(res.headers.get('content-length')) > previewBudget) {
          await res.body?.cancel()
          if (!c.signal.aborted) setLoaded(true)
          return
        }
        const blob = await res.blob()
        if (c.signal.aborted) return
        if (blob.size > previewBudget) {
          setLoaded(true)
          return
        }
        const url = URL.createObjectURL(blob)
        urls.set(bucket, { url, size: blob.size })
        bytes.current += blob.size
        while (urls.size > 120 || bytes.current > previewBudget) {
          const oldest = urls.keys().next().value
          const entry = urls.get(oldest)
          bytes.current -= entry.size
          URL.revokeObjectURL(entry.url)
          urls.delete(oldest)
        }
        setSrc(url)
      } catch {
        if (!c.signal.aborted) setLoaded(true)
      }
    }, 70)
    return () => {
      clearTimeout(timer)
      c.abort()
    }
  }, [api, item.id, bucket])
  function move(e) {
    const rect = e.currentTarget.getBoundingClientRect()
    const x = Math.min(rect.width, Math.max(0, e.clientX - rect.left))
    const margin = Math.min(rect.width / 2, innerWidth < 540 ? 72 : 88)
    const value = {
      time: (x / rect.width) * duration,
      left: Math.max(margin, Math.min(rect.width - margin, x)),
    }
    point(value)
    return value.time
  }
  function end() {
    dragging.current = false
    point(null)
    keep(false)
  }
  const pct = (t) => (duration ? Math.min(100, (t / duration) * 100) + '%' : '0%')
  const width = pct(dragging.current && hover ? hover.time : time)
  return (
    <div
      className={'seekbar-wrap' + (dragging.current ? ' scrubbing' : '')}
      id="seekbarWrap"
      role="slider"
      aria-label="播放位置"
      aria-valuemin={0}
      aria-valuemax={duration}
      aria-valuenow={time}
      tabIndex={0}
      onPointerDown={(e) => {
        if (!e.isPrimary || e.button !== 0) return
        dragging.current = true
        e.currentTarget.setPointerCapture(e.pointerId)
        keep(true)
        move(e)
      }}
      onPointerMove={(e) => {
        if (dragging.current || e.pointerType === 'mouse') move(e)
      }}
      onPointerUp={(e) => {
        if (dragging.current && duration) {
          const target = move(e)
          seek(target, true, cache.current.get(Math.floor(target / step) * step)?.url)
        }
        end()
      }}
      onPointerLeave={() => {
        if (!dragging.current) point(null)
      }}
      onPointerCancel={end}
      onLostPointerCapture={end}
    >
      <div className="seekbar-bg">
        <div className="seekbar-buf" style={{ width: pct(buffered) }} />
        <div className="seekbar-played" style={{ width }} />
        <div className="seekbar-thumb" style={{ left: width }} />
      </div>
      {hover && (
        <div className={'seekbar-preview' + (!loaded ? ' loading' : '')} style={{ left: hover.left }}>
          {src && (
            <img
              key={src}
              id="seekbarPreviewImg"
              src={src}
              alt=""
              className={loaded ? 'loaded' : ''}
              onLoad={() => setLoaded(true)}
              onError={() => {
                const entry = cache.current.get(bucket)
                if (!entry || entry.url !== src) return
                bytes.current -= entry.size
                URL.revokeObjectURL(src)
                cache.current.delete(bucket)
                setSrc('')
                setLoaded(true)
              }}
            />
          )}
          <div className="seekbar-preview-time">
            <span className="preview-spin" />
            {fmtTime(hover.time)}
          </div>
        </div>
      )}
    </div>
  )
}
