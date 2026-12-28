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
    upcoming: series
      .filter((s) => s.followUpId)
      .sort((a, b) => b.followUpDate - a.followUpDate)
      .map((s) => byId.get(s.followUpId))
      .filter(Boolean),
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
