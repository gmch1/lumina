import { useState, useMemo, useLayoutEffect, useRef } from 'react'
import Windowed from './Windowed'

const compare = new Intl.Collator(undefined, { numeric: true }).compare
const sorts = {
  name: (a, b) => compare(a.title, b.title),
  added: (a, b) => (b.addedAt ?? b.modifiedAt ?? 0) - (a.addedAt ?? a.modifiedAt ?? 0),
  duration: (a, b) => (b.duration || 0) - (a.duration || 0),
  size: (a, b) => (b.fileSize || 0) - (a.fileSize || 0),
}
function matches(item, filter) {
  if (!filter) return true
  if (item.mediaKind === 'photo') return false
  return filter === 'playing'
    ? item.isInProgress
    : filter === 'watched'
      ? item.isWatched
      : !item.isWatched && !item.isInProgress
}

export default function MediaGrid({ items, actions, children, view }) {
  const [sort, setSort] = useState(view.sort || ''),
    [filter, setFilter] = useState(view.filter || '')
  const [dense, setDense] = useState(() => {
    try {
      return localStorage.getItem('lumina.dense') === '1'
    } catch {
      return false
    }
  })
  const [selection, setSelection] = useState(null),
    [busy, setBusy] = useState(false)
  const toolbar = useRef()
  useLayoutEffect(() => {
    const container = toolbar.current.closest('.content')
    if (sort !== (view.sort || '') || filter !== (view.filter || '')) {
      view.sort = sort
      view.filter = filter
      view.top = container.scrollTop = 0
    }
  }, [sort, filter, view])
  const list = useMemo(() => {
    const filtered = filter ? items.filter((i) => matches(i, filter)) : items
    return sort ? [...filtered].sort(sorts[sort]) : filtered
  }, [items, sort, filter])
  const chosen = selection
    ? list.filter((i) => selection.get(i.id) === i.fingerprint && selection.has(i.id))
    : []
  const videos = chosen.filter((i) => i.mediaKind !== 'photo')
  if (selection && selection.size > 0 && chosen.length === 0) setSelection(null)
  function toggle(i) {
    if (busy) return
    const copy = new Map(selection)
    if (copy.has(i.id) && copy.get(i.id) === i.fingerprint) copy.delete(i.id)
    else copy.set(i.id, i.fingerprint)
    setSelection(copy)
  }
  async function mark(watched) {
    setBusy(true)
    try {
      await actions.mark(videos, watched)
      setSelection(null)
    } finally {
      setBusy(false)
    }
  }
  return (
    <>
      <div className={selection ? 'browse-tools selecting' : 'browse-tools'} ref={toolbar}>
        {selection ? (
          <>
            <button disabled={busy} onClick={() => setSelection(null)}>
              取消
            </button>
            <button
              disabled={busy}
              onClick={() =>
                setSelection(
                  chosen.length === list.length ? new Map() : new Map(list.map((i) => [i.id, i.fingerprint])),
                )
              }
            >
              {chosen.length === list.length ? '清空选择' : '全选'}
            </button>
            <span>已选 {chosen.length}</span>
            <button disabled={busy || !videos.length} onClick={() => mark(true)}>
              标为已看
            </button>
            <button disabled={busy || !videos.length} onClick={() => mark(false)}>
              标为未看
            </button>
            {actions.remove && (
              <button
                className="danger"
                disabled={busy || !chosen.length}
                onClick={() => actions.remove(chosen)}
              >
                删除…
              </button>
            )}
          </>
        ) : (
          <>
            <select aria-label="排序" value={sort} onChange={(e) => setSort(e.target.value)}>
              <option value="">默认顺序</option>
              <option value="name">名称 A–Z</option>
              <option value="added">最新添加</option>
              <option value="duration">时长从长到短</option>
              <option value="size">文件从大到小</option>
            </select>
            <select aria-label="观看状态" value={filter} onChange={(e) => setFilter(e.target.value)}>
              <option value="">全部状态</option>
              <option value="playing">观看中</option>
              <option value="unwatched">未看</option>
              <option value="watched">已看</option>
            </select>
            <button
              aria-pressed={dense}
              onClick={() => {
                setDense(!dense)
                try {
                  localStorage.setItem('lumina.dense', dense ? '0' : '1')
                } catch {}
              }}
            >
              {dense ? '标准视图' : '紧凑视图'}
            </button>
            <button onClick={() => setSelection(new Map())}>多选</button>
          </>
        )}
      </div>
      {list.length ? (
        <Windowed items={list} dense={dense}>
          {(i) =>
            children(
              i,
              selection ? toggle : null,
              selection?.has(i.id) && selection.get(i.id) === i.fingerprint,
            )
          }
        </Windowed>
      ) : (
        <div className="empty">
          <p>没有符合条件的内容</p>
          {filter && (
            <button className="btn-secondary" onClick={() => setFilter('')}>
              清除筛选
            </button>
          )}
        </div>
      )}
    </>
  )
}
