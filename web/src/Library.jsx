import { memo, useLayoutEffect, useRef, useMemo } from 'react'
import { buildFolderListing } from './catalog'
import MediaGrid from './MediaGrid'
import Windowed from './Windowed'

// Use one observer across shelves. Native lazy-loading alone can fetch several
// screens of overscan, especially for horizontal lists inside a virtual grid.
let coverObserver
function observeCover(img) {
  if (!img) return
  if (!('IntersectionObserver' in window)) {
    img.src = img.dataset.cover
    return
  }
  coverObserver ??= new IntersectionObserver(
    (entries) => {
      for (const { target, isIntersecting } of entries) {
        if (!isIntersecting || !target.isConnected) continue
        coverObserver.unobserve(target)
        target.src = target.dataset.cover
      }
    },
    { rootMargin: '240px 180px', scrollMargin: '120px 180px' },
  )
  coverObserver.observe(img)
  return () => {
    coverObserver.unobserve(img)
    img.removeAttribute('src')
  }
}

function hideFailedCover(e) {
  e.currentTarget.style.display = 'none'
}

function Cover({ url }) {
  return (
    url && (
      <img
        key={url}
        ref={observeCover}
        data-cover={url}
        decoding="async"
        alt=""
        onLoad={(e) => e.currentTarget.classList.add('loaded')}
        onError={hideFailedCover}
      />
    )
  )
}

const Card = memo(function Card({ entry, kind, actions, toggle, selected }) {
  const folder = kind === 'folders' ? entry : null
  const series = kind === 'series'
  const item = folder?.singleItem || entry
  const directory = folder && !folder.singleItem
  const url = entry.coverUrl || item.thumbUrl
  const title = item.title || entry.name
  const more = directory ? { 'data-folder-more': entry.path } : { 'data-more-id': item.id }
  const run = () =>
    directory ? actions.folder(entry.path) : series ? actions.series(item) : actions.play(item)
  const data = directory
    ? { 'data-folder-path': entry.path }
    : series
      ? { 'data-series-id': item.id }
      : { 'data-play-id': item.id, 'data-kind': item.mediaKind }
  const subtitle = directory
    ? entry.itemCount + ' 个文件'
    : item.isDownloading
      ? '下载未完成'
      : [item.year, item.secondaryTitle || item.videoCodec || (series ? '剧集' : '')]
          .filter(Boolean)
          .join(' · ') || item.formattedFileSize
  return (
    <div
      className={'card' + (selected ? ' selected' : '')}
      {...data}
      onClick={() => (toggle ? toggle(item) : run())}
      tabIndex={0}
      onKeyDown={(e) => {
        if (e.key === 'Enter' && e.target === e.currentTarget) toggle ? toggle(item) : run()
      }}
    >
      {folder && <div className="folder-tab-edge" />}
      <div className="card-thumb">
        <svg
          className="cover-placeholder"
          aria-hidden="true"
          viewBox="0 0 24 24"
          fill="none"
          stroke="currentColor"
          strokeWidth="1.4"
        >
          <rect x="2" y="4" width="20" height="16" rx="3" />
          {item.mediaKind === 'photo' ? <path d="m3 17 6-6 4 4 3-3 6 6M16 8h2" /> : <path d="M10 9v6l5-3z" />}
        </svg>
        <Cover url={url} />
        <div className="card-vignette" />
        <div className="card-top">
          <div className="chips">
            {folder && <span className="folder-badge">文件夹</span>}
            {(item.isDownloading || !!entry.downloadingCount) && (
              <span className="pill downloading">下载中</span>
            )}
            {item.resolutionBadge && (
              <span className={item.resolutionBadge === '4K' ? 'pill accent' : 'pill'}>
                {item.resolutionBadge}
              </span>
            )}
            {item.hdrType && <span className="pill accent">{item.hdrType}</span>}
            {item.isWatched && <span className="watched-badge">已看</span>}
          </div>
          {toggle ? (
            <button className="pick" aria-label={'选择 ' + title} aria-pressed={!!selected}>
              {selected ? '✓' : ''}
            </button>
          ) : series ? (
            <span className="dur-pill">{item.episodeCountText}</span>
          ) : (
            <button
              className="card-more-btn"
              {...more}
              aria-label="更多操作"
              onClick={(e) => {
                e.stopPropagation()
                actions.menu(e, directory ? 'folder' : 'item', item)
              }}
            >
              •••
            </button>
          )}
        </div>
        {!toggle && !directory && !series && !item.isDownloading && (
          <div className="play-hover">
            <div className="play-circle">▶</div>
          </div>
        )}
        <div className="card-bottom" style={{ bottom: item.isInProgress ? 12 : 9 }}>
          {item.episodeCode ? <span className="dur-pill">{item.episodeCode}</span> : <span />}
          {(directory || item.formattedDuration) && (
            <span className="dur-pill">{directory ? entry.itemCount + ' 项' : item.formattedDuration}</span>
          )}
        </div>
        {item.isInProgress && (
          <div className="progress-track">
            <div
              className="progress-fill"
              style={{ width: Math.max(4, Math.min(100, item.progress * 100)) + '%' }}
            />
          </div>
        )}
      </div>
      <div className="card-title">{title}</div>
      <div className="card-sub">{subtitle}</div>
    </div>
  )
})
const SourceCard = memo(function SourceCard({ source: s, open }) {
  return (
    <div
      className="lib-card"
      role="button"
      tabIndex={0}
      data-open-source={s.id}
      onClick={() => open(s.id)}
      onKeyDown={(event) => {
        if (event.key === 'Enter' || event.key === ' ') {
          event.preventDefault()
          open(s.id)
        }
      }}
    >
      <Cover url={s.thumbUrl} />
      <div className="lib-card-grad" />
      <div className="lib-card-inner">
        <div className="lib-card-top">
          <span className={'lib-cat-pill ' + s.contentType}>{s.contentTypeLabel || '媒体库'}</span>
          <span className="dur-pill">{s.kind}</span>
        </div>
        <div>
          <div className="lib-card-title">{s.name}</div>
          <div className="lib-card-sub">{s.itemCount || 0} 项内容</div>
        </div>
      </div>
    </div>
  )
})
function ResumeBanner({ item, actions }) {
  const remaining = Math.ceil((item.duration - item.playbackPosition) / 60)
  return (
    <section className="resume-banner" aria-label="上次播放">
      {item.thumbUrl && (
        <img
          key={item.thumbUrl}
          src={item.thumbUrl}
          alt=""
          fetchPriority="high"
          decoding="async"
          onError={hideFailedCover}
        />
      )}
      <div className="resume-info">
        <div className="resume-meta">
          <strong>上次播放</strong>
          {item.episodeCode && <span>{item.episodeCode}</span>}
          {remaining > 0 && <span>还剩 {remaining} 分钟</span>}
        </div>
        <h2 title={item.title}>{item.title}</h2>
        {item.progress > 0 && <progress aria-label="观看进度" value={item.progress} max="1" />}
        <div className="btn-row">
          <button className="btn-primary" data-play-id={item.id} onClick={() => actions.play(item)}>
            <svg width="14" height="14" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true">
              <path d="M2 1v14l12-7z" />
            </svg>
            继续播放
          </button>
          <button
            className="btn-secondary"
            data-more-id={item.id}
            aria-label="更多操作"
            onClick={(e) => actions.menu(e, 'item', item)}
          >
            •••
          </button>
        </div>
      </div>
    </section>
  )
}

export const shelves = [
  ['continueWatching', '继续观看'],
  ['upcoming', '继续追剧'],
  ['sources', '媒体库'],
  ['recentlyAdded', '最近添加'],
  ['movies', '电影'],
  ['series', '剧集'],
  ['homeMedia', '家庭视频与照片'],
  ['favorites', '收藏'],
  ['later', '稍后观看'],
]
export const Library = memo(function Library({ lib, route, query, actions, privateMode, error, retry }) {
  const container = useRef()
  const { source, series, season, folder = '', mode } = route
  // View state lives only for the current space. Don't put search terms or private paths in history.
  const memory = useRef(new Map())
  const id = JSON.stringify([
    route.section || '',
    source || '',
    series || '',
    series ? season : 0,
    folder,
    source ? mode : '',
    query,
  ])
  const view = useMemo(() => memory.current.get(id) || { top: 0, shelves: {} }, [id])
  useLayoutEffect(() => {
    if (!lib) return
    const node = container.current
    memory.current.delete(id)
    memory.current.set(id, view)
    if (memory.current.size > 40) memory.current.delete(memory.current.keys().next().value)
    const top = view.top
    // Only retry offsets clamped by a virtual grid's initial one-card render.
    // A user scroll between layout and paint takes precedence over the retry.
    const retries = []
    function restore(el, axis, value) {
      el[axis] = value
      const applied = el[axis]
      if (value > applied + 1)
        retries.push(() => {
          if (el[axis] === applied) el[axis] = value
        })
    }
    restore(node, 'scrollTop', top)
    for (const el of node.querySelectorAll('.shelf')) {
      const key = el.closest('[data-shelf]')?.dataset.shelf
      if (key && view.shelves[key]) restore(el, 'scrollLeft', view.shelves[key])
    }
    let frame
    const save = (e) => {
      if (frame != null) return
      if (e.target === node) view.top = node.scrollTop
      else if (e.target.classList.contains('shelf')) {
        const key = e.target.closest('[data-shelf]')?.dataset.shelf
        if (key) view.shelves[key] = e.target.scrollLeft
      }
    }
    if (retries.length)
      frame = requestAnimationFrame(() => {
        frame = null
        for (const retry of retries) retry()
        view.top = node.scrollTop
        for (const el of node.querySelectorAll('.shelf')) save({ target: el })
      })
    node.addEventListener('scroll', save, true)
    return () => {
      if (frame != null) cancelAnimationFrame(frame)
      node.removeEventListener('scroll', save, true)
    }
  }, [id, view, !!lib])
  const resume = lib?.continueWatching.find(
    (item) => !item.isDownloading && !item.isTempDownload && item.mediaKind !== 'photo',
  )
  // Keep the full lists intact for search and “查看全部”.
  const home = useMemo(() => {
    if (!resume) return lib
    const omitResume = (item) => item.id !== resume.id
    return {
      ...lib,
      continueWatching: lib.continueWatching.filter(omitResume),
      recentlyAdded: lib.recentlyAdded.filter(omitResume),
      movies: lib.movies.filter(omitResume),
    }
  }, [lib, resume])
  const matches = useMemo(() => {
    if (!query || !lib) return []
    const term = query.toLowerCase()
    return lib.allItems.filter((item) =>
      [item.title, item.secondaryTitle, item.seriesName, item.relativePath].some((value) =>
        value?.toLowerCase().includes(term),
      ),
    )
  }, [query, lib])
  function cards(items, kind, horizontal = false) {
    if (!kind && !horizontal)
      return (
        <MediaGrid view={view} items={items} actions={actions}>
          {(entry, toggle, selected) => <Card key={entry.id} {...{ entry, actions, toggle, selected }} />}
        </MediaGrid>
      )
    return (
      <Windowed items={items} horizontal={horizontal}>
        {(entry) =>
          kind === 'sources' ? (
            <SourceCard key={entry.id} source={entry} open={actions.source} />
          ) : (
            <Card key={entry.id || entry.path} entry={entry} kind={kind} actions={actions} />
          )
        }
      </Windowed>
    )
  }
  function page() {
    if (error)
      return (
        <div className="empty">
          {error}
          <p>
            <button className="btn-primary" id="retryLoadAllBtn" onClick={retry}>
              重新连接
            </button>
          </p>
        </div>
      )
    if (!lib) return <div className="empty">正在加载媒体库…</div>
    if (query)
      return matches.length ? (
        <>
          <h2>搜索结果 ({matches.length})</h2>
          {cards(matches)}
        </>
      ) : (
        <div className="empty">未找到匹配「{query}」的内容</div>
      )
    if (route.section) {
      if (route.section === 'sources')
        return (
          <div className="library-browser">
            {lib.allItems.length > 0 && <h2>按类型浏览</h2>}
            <div className="category-links">
              {[
                ['all', '全部媒体'],
                ...shelves.filter(([k]) => !['sources', 'favorites', 'later'].includes(k)),
              ].map(([key, label]) => {
                const count = key === 'all' ? lib.allItems.length : lib[key]?.length
                return count ? (
                  <button key={key} onClick={() => actions.section(key)}>
                    {label}
                    <small>{count} ›</small>
                  </button>
                ) : null
              })}
            </div>
            <div className="section-head">
              <h2>媒体库</h2>
              <button className="see-all" onClick={actions.add}>
                ＋ 添加媒体库
              </button>
            </div>
            {lib.sources.length ? (
              cards(lib.sources, 'sources')
            ) : (
              <div className="empty">还没有添加媒体库</div>
            )}
          </div>
        )
      if (['favorites', 'later'].includes(route.section)) {
        if (privateMode) return null
        const list = route.section
        return (
          <>
            <div className="list-switch">
              {[
                ['favorites', '收藏'],
                ['later', '稍后观看'],
              ].map(([k, label]) => (
                <button key={k} aria-pressed={k === list} onClick={() => actions.section(k, true)}>
                  {label} · {lib[k].length}
                </button>
              ))}
            </div>
            {lib[list].length ? (
              cards(lib[list])
            ) : (
              <div className="empty">
                点影片上的「•••」，选择「{list === 'favorites' ? '加入收藏' : '加入稍后观看'}」
              </div>
            )}
          </>
        )
      }
      let items = route.section === 'all' ? lib.allItems : lib[route.section] || []
      if (route.section === 'recentlyAdded') {
        const home = new Set(lib.homeMedia.map((item) => item.id))
        items = lib.allItems
          .filter((item) => !home.has(item.id) && item.mediaKind !== 'photo')
          .sort((a, b) => (b.addedAt ?? b.modifiedAt ?? 0) - (a.addedAt ?? a.modifiedAt ?? 0))
      }
      return cards(items, ['sources', 'series'].includes(route.section) ? route.section : undefined)
    }
    const show = lib.series.find((s) => s.id === series)
    if (show) {
      const seasons = show.seasons || [],
        sn = seasons.includes(season) ? season : (seasons[0] ?? 1)
      const eps = show.episodes.filter((e) => (e.seasonNumber ?? 1) === sn)
      const playable = (e) => !e.isDownloading && !e.isTempDownload
      const next =
        eps.find((e) => e.id === show.nextUpId && playable(e)) ||
        eps.find((e) => e.isInProgress && playable(e)) ||
        eps.find((e) => !e.isWatched && playable(e)) ||
        eps.find(playable)
      const previous = show.episodes.find(
        (e) => e.id === show.nextUpId && e.isInProgress && playable(e) && !eps.includes(e),
      )
      return (
        <>
          <div className="hero" style={{ height: 290 }}>
            {show.thumbUrl && (
              <img
                key={show.thumbUrl}
                src={show.thumbUrl}
                decoding="async"
                alt=""
                onError={hideFailedCover}
              />
            )}
            <div className="hero-grad" />
            <div className="hero-body">
              <div className="badges">
                <span className="pill accent">剧集</span>
                <span className="pill">{show.episodeCountText}</span>
              </div>
              <div className="hero-title">{show.title}</div>
              <div className="hero-sub">{show.secondaryTitle}</div>
              <div className="btn-row">
                {next && (
                  <button className="btn-primary" data-play-id={next.id} onClick={() => actions.play(next)}>
                    ▶ {next.isInProgress ? '继续' : '播放'} 第 {next.episodeNumber || eps.indexOf(next) + 1}{' '}
                    集
                  </button>
                )}
                {previous && (
                  <button className="btn-secondary" onClick={() => actions.play(previous)}>
                    续播 {previous.episodeCode || '上次进度'}
                  </button>
                )}
                {!next && <span>本季暂无可播放的剧集</span>}
              </div>
            </div>
          </div>
          {actions.remove && (
            <button
              className="series-delete"
              id="deleteSeriesBtn"
              onClick={() => actions.remove(show.episodes)}
            >
              删除整部剧集…
            </button>
          )}
          {seasons.length > 1 && (
            <div className="season-tabs">
              {seasons.map((n) => (
                <button
                  key={n}
                  data-season={n}
                  className={'season-tab' + (sn === n ? ' active' : '')}
                  onClick={() => actions.series(show, n)}
                >
                  {n === 0 ? '特别篇' : `第 ${n} 季`}
                </button>
              ))}
            </div>
          )}
          <div className="section">
            <div className="section-head">
              <h2>{sn === 0 ? '特别篇' : `第 ${sn} 季`}</h2>
              <span className="section-count">共 {eps.length} 集</span>
            </div>
            {cards(eps)}
          </div>
        </>
      )
    }
    const src = lib.sources?.find((s) => s.id === source)
    if (src) {
      const all = lib.bySource.get(source) || []
      const folders = mode === 'folders'
      const listing = folders ? buildFolderListing(all, folder) : { folders: [], files: all }
      const parts = folder.split('/').filter(Boolean)
      return (
        <>
          <div className="sub-toolbar">
            <div className="breadcrumbs">
              {folders && folder ? (
                [src.name, ...parts].map((name, i) => {
                  const path = parts.slice(0, i).join('/')
                  return (
                    <button
                      key={path}
                      className="crumb-btn"
                      data-crumb-path={path}
                      onClick={() => actions.folder(path)}
                    >
                      {i ? '› ' : ''}
                      {name}
                    </button>
                  )
                })
              ) : (
                <span>
                  {src.contentTypeLabel} · {src.kind} · 共 {all.length} 项
                </span>
              )}
            </div>
            <div className="chips">
              <div className="view-seg">
                {['flat', 'folders'].map((m) => (
                  <button
                    key={m}
                    className={'view-seg-btn' + (mode === m ? ' active' : '')}
                    data-src-mode={m}
                    onClick={() => actions.mode(m)}
                  >
                    {m === 'flat' ? '平铺' : '文件夹'}
                  </button>
                ))}
              </div>
              <button
                className="scrape-pill-btn"
                id="pageScrapeBtn"
                onClick={() => actions.job('/sources/' + src.id + '/scrape')}
              >
                更新媒体信息
              </button>
            </div>
          </div>
          {!!listing.folders.length && (
            <div style={{ marginBottom: 24 }}>{cards(listing.folders, 'folders')}</div>
          )}
          {!!listing.files.length && cards(listing.files)}
          {!listing.folders.length && !listing.files.length && <div className="empty">该目录为空</div>}
        </>
      )
    }
    if (!shelves.some(([k]) => lib[k]?.length))
      return (
        <div className="empty">
          <p>{privateMode ? '隐私空间暂无媒体库' : '还没有添加媒体库'}</p>
          <p className="empty-hint">可在这里连接 NAS。添加本地文件夹，请打开 Mac 上的 Lumina。</p>
          <button className="btn-primary" id="emptyAddSourceBtn" onClick={actions.add}>
            + 添加媒体库
          </button>
        </div>
      )
    const onlySource = lib.sources.length === 1 && lib.sources[0]
    const allMedia = (
      <button className="scrape-pill-btn" onClick={() => actions.section('all')}>
        全部媒体 · {lib.allItems.length}
      </button>
    )
    return (
      <>
        {resume && <ResumeBanner item={resume} actions={actions} />}
        {onlySource ? (
          <div className="source-strip">
            <button data-open-source={onlySource.id} onClick={() => actions.source(onlySource.id)}>
              <svg
                width="22"
                height="22"
                viewBox="0 0 24 24"
                fill="none"
                stroke="currentColor"
                strokeWidth="1.7"
                aria-hidden="true"
              >
                <path d="M2 6a2 2 0 0 1 2-2h5l3 3h8a2 2 0 0 1 2 2v9a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2Z" />
              </svg>
              <span>{onlySource.name}</span>
              <small>{onlySource.kind}</small>
            </button>
            {allMedia}
          </div>
        ) : (
          !lib.sources.length && allMedia
        )}
        {!privateMode && (home.later.length > 0 || home.favorites.length > 0) && (
          <div className="saved-links">
            {[
              ['favorites', '收藏'],
              ['later', '稍后观看'],
            ].map(
              ([key, label]) =>
                home[key].length > 0 && (
                  <button key={key} data-section={key} onClick={() => actions.section(key)}>
                    {label}
                    <span>{home[key].length} ›</span>
                  </button>
                ),
            )}
          </div>
        )}
        {shelves.map(([kind, label]) => {
          if (kind === 'later' || kind === 'favorites') return null
          if (kind === 'sources' && onlySource) return null
          const rows = home[kind]
          return rows?.length ? (
            <section className="section" key={kind} data-shelf={kind}>
              <div className="section-head">
                <h2>{label}</h2>
                <span className="section-count">{rows.length}</span>
                <button className="see-all" data-section={kind} onClick={() => actions.section(kind)}>
                  查看全部 ›
                </button>
                {kind === 'sources' && allMedia}
              </div>
              {cards(rows, kind, true)}
            </section>
          ) : null
        })}
      </>
    )
  }
  return (
    <div className="content" id="content" ref={container}>
      <div key={id}>{page()}</div>
    </div>
  )
})
