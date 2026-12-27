import { useLayoutEffect, useRef, useState } from 'react'

// The CSS grid determines column width. Only the visible rows and three
// overscan rows on each side have mounted React children.
export default function Windowed({ items, horizontal = false, dense = false, children, style }) {
  const host = useRef(null)
  const [range, setRange] = useState({ start: 0, end: 1, step: 0, cols: 1 })
  const virtual = items.length > 60
  useLayoutEffect(() => {
    if (!virtual) return
    const node = host.current
    const viewport = horizontal ? node : node.closest('.content')
    let frame, cols, step
    function paint() {
      frame = 0
      if (!step) return
      const offset = horizontal
        ? node.scrollLeft
        : viewport.getBoundingClientRect().top - node.getBoundingClientRect().top
      const length = horizontal ? viewport.clientWidth : viewport.clientHeight
      const first = Math.max(0, Math.min(Math.ceil(items.length / cols) - 1, Math.floor(offset / step) - 3))
      const last = Math.max(first + 1, Math.ceil((offset + length) / step) + 3)
      const start = first * cols,
        end = Math.min(last * cols, items.length)
      setRange((r) =>
        r.start === start && r.end === end && r.step === step && r.cols === cols
          ? r
          : { start, end, step, cols },
      )
    }
    function measure() {
      if (!node.firstElementChild || !node.clientWidth) return
      const css = getComputedStyle(node)
      cols = horizontal ? 1 : css.gridTemplateColumns.split(' ').length
      const rect = node.firstElementChild.getBoundingClientRect()
      step = horizontal ? rect.width + parseFloat(css.columnGap) : rect.height + parseFloat(css.rowGap)
      cancelAnimationFrame(frame)
      paint()
    }
    function scroll() {
      if (!frame) frame = requestAnimationFrame(paint)
    }
    const observer = new ResizeObserver(measure)
    observer.observe(viewport)
    viewport.addEventListener('scroll', scroll, { passive: true })
    measure()
    return () => {
      observer.disconnect()
      cancelAnimationFrame(frame)
      viewport.removeEventListener('scroll', scroll)
    }
  }, [virtual, horizontal, items.length, dense])
  const { start, end, step, cols } = range
  const from = start >= items.length ? 0 : start
  const before = (from / cols) * step,
    after = Math.max(0, Math.ceil((items.length - end) / cols)) * step
  const spacing = horizontal
    ? { '--before': before + 'px', '--after': after + 'px' }
    : { paddingTop: before, paddingBottom: after }
  return (
    <div
      ref={host}
      className={(horizontal ? 'shelf' : dense ? 'grid dense' : 'grid') + (virtual ? ' windowed' : '')}
      style={{ ...style, ...(virtual ? spacing : {}) }}
    >
      {(virtual ? items.slice(from, end) : items).map(children)}
    </div>
  )
}
