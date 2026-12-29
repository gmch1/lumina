export function hydrateLibrary(raw, saved) {
  raw = raw || {}
  const allItems = raw.allItems || []
  const byId = new Map()
  const bySource = new Map()
  for (const item of allItems) {
    byId.set(item.id, item)
    if (!bySource.has(item.sourceId)) bySource.set(item.sourceId, [])
    bySource.get(item.sourceId).push(item)
  }
  const resolveList = (ids, fallback) =>
    Array.isArray(ids) ? ids.map((id) => byId.get(id)).filter(Boolean) : fallback || []

  const series = (raw.series || []).map((s) => ({
    ...s,
    episodes: Array.isArray(s.episodeIds)
      ? s.episodeIds.map((id) => byId.get(id)).filter(Boolean)
      : s.episodes || [],
  }))

  return {
    ...raw,
    favorites: resolveList(saved?.favorites),
    later: resolveList(saved?.later),
    upcoming: upcoming(series, byId),
    sources: raw.sources || [],
    allItems,
    byId,
    bySource,
    hero: raw.heroId ? byId.get(raw.heroId) : raw.hero || null,
    continueWatching: resolveList(raw.continueWatchingIds, raw.continueWatching),
    recentlyAdded: resolveList(raw.recentlyAddedIds, raw.recentlyAdded),
    movies: resolveList(raw.movieIds, raw.movies),
    homeMedia: resolveList(raw.homeMediaIds, raw.homeMedia),
    series,
  }
}

function upcoming(series, byId) {
  return series
    .filter((s) => s.followUpId)
    .sort((a, b) => b.followUpDate - a.followUpDate)
    .map((s) => byId.get(s.followUpId))
    .filter(Boolean)
}

// Keep unchanged items, series and folder indexes referentially stable.
export function refreshLibrary(previous, data, saved) {
  if (data && !Object.hasOwn(data, 'progressItems')) return hydrateLibrary(data, saved)
  if (!previous) return null
  let library = previous
  if (data) {
    if (
      !Array.isArray(data.progressItems) ||
      !data.progressItems.length ||
      data.progressItems.some((item) => !item?.id) ||
      !Array.isArray(data.series) ||
      !Array.isArray(data.continueWatchingIds) ||
      data.continueWatchingIds.some((id) => !previous.byId.has(id))
    )
      return null
    const updates = new Map(data.progressItems.map((item) => [item.id, item]))
    const byId = new Map(previous.byId)
    const sources = new Set()
    for (const [id, item] of updates) {
      const old = byId.get(id)
      if (!old || old.fingerprint !== item.fingerprint || old.sourceId !== item.sourceId) return null
      byId.set(id, item)
      sources.add(item.sourceId)
    }
    const replace = (list) => list.map((item) => updates.get(item.id) || item)
    const bySource = new Map(previous.bySource)
    for (const id of sources) bySource.set(id, replace(bySource.get(id)))
    const changed = new Map()
    for (const show of data.series) {
      if (!show?.id || !Array.isArray(show.episodeIds) || !show.episodeIds.length) return null
      const episodes = show.episodeIds.map((id) => byId.get(id))
      if (episodes.some((ep) => !ep || ep.seriesKey !== show.id)) return null
      changed.set(show.id, { ...show, episodes })
    }
    const series = changed.size ? previous.series.map((s) => changed.get(s.id) || s) : previous.series
    library = {
      ...previous,
      byId,
      bySource,
      series,
      allItems: replace(previous.allItems),
      movies: replace(previous.movies),
      homeMedia: replace(previous.homeMedia),
      recentlyAdded: replace(previous.recentlyAdded),
      heroId: data.heroId,
      hero: byId.get(data.heroId) || null,
      continueWatchingIds: data.continueWatchingIds,
      continueWatching: data.continueWatchingIds.map((id) => byId.get(id)).filter(Boolean),
      upcoming: changed.size ? upcoming(series, byId) : replace(previous.upcoming),
    }
  }
  // Saved lists come from /info and can change even on a 304.
  for (const key of ['favorites', 'later']) {
    const list = (saved?.[key] || []).map((id) => library.byId.get(id)).filter(Boolean)
    if (list.length !== library[key].length || list.some((item, i) => item !== library[key][i]))
      library = { ...library, [key]: list }
  }
  return library
}

const comparePaths = new Intl.Collator(undefined, { numeric: true }).compare
// Keys belong to a single hydrated library. Replacing it drops its indexes too.
const folderIndexes = new WeakMap()
export function buildFolderListing(items, currentPath) {
  let index = folderIndexes.get(items)
  if (!index) {
    index = new Map()
    const root = { files: [], children: new Map() }
    index.set('', root)
    const pathOf = (item) => item.relativePath || item.title || ''
    const sorted = [...items].sort((a, b) => comparePaths(pathOf(a), pathOf(b)))
    for (const item of sorted) {
      const segments = pathOf(item)
        .split(/[\\/]+/)
        .filter(Boolean)
      if (!segments.length) continue
      let node = root,
        path = ''
      for (let i = 0; i < segments.length - 1; i++) {
        const name = segments[i]
        path = path ? path + '/' + name : name
        if (!node.children.has(name)) {
          const child = { name, path, files: [], children: new Map(), items: [], downloadingCount: 0 }
          node.children.set(name, child)
          index.set(path, child)
        }
        node = node.children.get(name)
        node.items.push(item)
        if (item.thumbUrl && !node.fallback) node.fallback = item.thumbUrl
        if (item.thumbUrl && !item.isDownloading && !node.cover) node.cover = item.thumbUrl
      }
      node.files.push(item)
      if (node !== root && item.isDownloading) node.downloadingCount++
    }
    folderIndexes.set(items, index)
  }
  const node = index.get(currentPath.replace(/\/+$/, ''))
  if (!node) return { folders: [], files: [] }
  if (!node.listing) {
    const folders = [...node.children.values()]
      .sort((a, b) => comparePaths(a.path, b.path))
      .map((child) => ({
        name: child.name,
        path: child.path,
        items: child.items,
        itemCount: child.items.length,
        subfolderCount: child.children.size,
        downloadingCount: child.downloadingCount,
        coverUrl: child.cover || child.fallback || '',
        singleItem: child.items.length === 1 && !child.children.size ? child.items[0] : null,
      }))
    node.listing = { folders, files: node.files }
  }
  return node.listing
}

export function fmtTime(sec) {
  sec = Math.max(0, Math.floor(sec || 0))
  const h = Math.floor(sec / 3600),
    m = Math.floor((sec % 3600) / 60),
    s = sec % 60
  return h > 0
    ? `${h}:${String(m).padStart(2, '0')}:${String(s).padStart(2, '0')}`
    : `${m}:${String(s).padStart(2, '0')}`
}
