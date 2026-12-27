import { useState, useEffect, useRef, useMemo, useDeferredValue } from 'react'
import { useSession, useEvent, useKey, tokenKey, json, post } from './api'
import { hydrateLibrary } from './catalog'
import { Library, shelves } from './Library'
import { Shell, Console, useConsole } from './Shell'
import { Dialog, Pin, Lightbox } from './Dialogs'
import Cast from './Cast'
import Player from './Player'

function currentRoute() {
  const privatePath = /^\/private(\/|$)/.test(location.pathname)
  const [kind, raw] = location.pathname
    .replace(/^\/private(?=\/|$)/, '')
    .split('/')
    .filter(Boolean)
  const params = new URLSearchParams(location.search)
  let id
  try {
    id = raw && decodeURIComponent(raw)
  } catch {}
  return {
    privatePath,
    section: kind === 'browse' && (id === 'all' || shelves.some(([key]) => key === id)) ? id : null,
    source: kind === 'library' ? id : null,
    series: kind === 'series' ? id : null,
    season: Number(params.get('s')) || 1,
    watch: kind === 'watch' ? id : null,
    start: params.has('t') ? Number(params.get('t')) : null,
  }
}
function remember(path, replace = false) {
  if (replace) history.replaceState({ lumina: true }, '', path)
  else if (location.pathname + location.search !== path) history.pushState({ lumina: true }, '', path)
}

export default function Cinema() {
  const [token, setToken] = useState(() => {
    try {
      return sessionStorage.getItem(tokenKey) || ''
    } catch {
      return ''
    }
  })
  const [target, setTarget] = useState(() => currentRoute())
  const change = useEvent((next, route = {}) => {
    try {
      if (next) sessionStorage.setItem(tokenKey, next)
      else sessionStorage.removeItem(tokenKey)
    } catch {}
    remember(next ? '/private' : '/', true)
    setTarget(route)
    setToken(next)
  })
  const lock = useEvent(() => {
    if (!token) return
    change('')
    fetch('/api/private/lock', post({}, { 'X-Lumina-Private-Token': token }, { keepalive: true })).catch(
      () => {},
    )
  })
  return (
    <Space key={token ? 'private' : 'normal'} token={token} initial={target} unlock={change} lock={lock} />
  )
}

function Space({ token, initial, unlock, lock }) {
  const api = useSession(token, lock)
  const [info, setInfo] = useState(null),
    [lib, setLib] = useState(null),
    [error, setError] = useState('')
  const [route, setRoute] = useState(() => {
    let mode = 'flat'
    try {
      if (localStorage.getItem('lumina.web.viewMode') === 'folders') mode = 'folders'
    } catch {}
    return { ...(!token && initial.privatePath ? {} : initial), mode }
  })
  const [search, setSearch] = useState(''),
    [drawer, setDrawer] = useState(false),
    [modal, open] = useState(null)
  const [message, setMessage] = useState(null),
    [cast, setCast] = useState(null),
    [active, setActive] = useState('')
  const [playing, setPlaying] = useState(null),
    [photo, setPhoto] = useState(null)
  const query = useDeferredValue(search.trim())
  const notification = useRef(),
    pending = useRef(),
    player = useRef(),
    first = useRef(true)
  const toast = useEvent((text, err = false) => {
    if (api.controller.signal.aborted) return
    setMessage({ text, err })
    clearTimeout(notification.current)
    notification.current = setTimeout(() => setMessage(null), err ? 3600 : 2200)
  })
  const reload = useEvent(async () => {
    pending.current?.abort()
    const c = (pending.current = new AbortController())
    try {
      const [config, raw] = await Promise.all([
        json('/api/info', { signal: c.signal }),
        api.request('/library', undefined, c.signal),
      ])
      if (c.signal.aborted) return
      if (token && config.webPrivateEnabled === false) {
        lock()
        return
      }
      setInfo(config)
      setActive(config.castActiveTitle || '')
      setError('')
      const library = hydrateLibrary(raw)
      setLib(library)
      if (first.current) {
        first.current = false
        if (!token && initial.privatePath) {
          remember('/', true)
          if (config.webPrivateEnabled !== false) open({ type: 'pin', target: initial })
        } else {
          if (token) remember('/private', true)
          if (initial.watch) watchRoute(initial, library)
        }
      }
    } catch (e) {
      if (c.signal.aborted) return
      if (lib) toast(e.message, true)
      else setError('无法连接 Mac 端 Lumina 服务，请确认设备未休眠且在同一局域网')
    }
  })
  useEffect(() => {
    reload()
    return () => {
      pending.current?.abort()
      clearTimeout(notification.current)
    }
  }, [reload])
  const consoleState = useConsole(api, !!lib, reload, toast)
  const close = useEvent(() => open(null))
  const navigate = useEvent((next = {}, replace = false) => {
    setRoute({ mode: route.mode, ...next })
    setSearch('')
    setDrawer(false)
    open(null)
    const path = next.section
      ? '/browse/' + next.section
      : next.series
        ? '/series/' + encodeURIComponent(next.series) + (next.season > 1 ? '?s=' + next.season : '')
        : next.source
          ? '/library/' + encodeURIComponent(next.source)
          : '/'
    if (!token) remember(path, replace)
  })
  const watchRoute = useEvent((r, data = lib) => {
    const item =
      data?.byId.get(r.watch) || data?.allItems.find((i) => i.id.toLowerCase() === r.watch?.toLowerCase())
    if (!item || item.mediaKind === 'photo' || item.isTempDownload) {
      navigate({}, true)
      setPlaying(null)
      return
    }
    setPlaying({ item, start: r.start, back: false })
  })
  const back = useEvent(() => {
    player.current?.flush()
    if (!token && playing?.back) {
      history.back()
      return
    }
    setPlaying(null)
    if (!token)
      navigate(
        playing?.item.seriesKey ? { series: playing.item.seriesKey, season: playing.item.seasonNumber } : {},
        true,
      )
    api.afterWrites(reload)
  })
  useEffect(() => {
    function pop() {
      const next = currentRoute()
      if (token) {
        remember('/private', true)
        setPlaying(null)
        return
      }
      setCast(null)
      setPhoto(null)
      open(null)
      if (player.current) {
        player.current.flush()
        api.afterWrites(reload)
      }
      if (next.watch) watchRoute(next)
      else if (playing?.back) setPlaying(null)
      else {
        setPlaying(null)
        setRoute((r) => ({ ...next, mode: r.mode }))
        setSearch('')
      }
    }
    // Next owns the exported shell. The library uses native history for all deep links.
    window.addEventListener('popstate', pop)
    return () => window.removeEventListener('popstate', pop)
  }, [token, watchRoute, api, reload, playing])
  const play = useEvent((item, fromZero = false) => {
    if (item.isTempDownload) {
      toast('该文件尚未下载完成', true)
      return
    }
    if (item.isDownloading && !confirm('该视频尚未下载完成，仍要播放吗？')) return
    open(null)
    if (item.mediaKind === 'photo') {
      setPhoto(item)
      return
    }
    if (!token) remember('/watch/' + encodeURIComponent(item.id), !!playing)
    setPlaying({ item, start: fromZero ? 0 : null, back: playing?.back ?? true })
  })
  const canCast = !!info?.castEnabled && !token
  const showCast = useEvent(async (item) => {
    if (!canCast) return
    const lifetime = api.controller.signal
    try {
      if (document.fullscreenElement || document.webkitFullscreenElement)
        await (document.exitFullscreen || document.webkitExitFullscreen)?.call(document)
      const v = player.current?.video
      if (v?.webkitDisplayingFullscreen) v.webkitExitFullscreen?.()
      for (
        let i = 0;
        i < 20 &&
        (document.fullscreenElement || document.webkitFullscreenElement || v?.webkitDisplayingFullscreen);
        i++
      )
        await new Promise((resolve) => setTimeout(resolve, 50))
      if (document.fullscreenElement || document.webkitFullscreenElement || v?.webkitDisplayingFullscreen)
        throw Error()
      if (!lifetime.aborted) {
        open(null)
        setCast({ item, player: item === playing?.item ? player.current : null })
      }
    } catch {
      toast('请先退出全屏再投屏', true)
    }
  })
  const job = useEvent(async (path) => {
    try {
      await api.request(path, { force: false })
      toast('已提交任务')
      consoleState.poll()
    } catch (e) {
      toast(e.message, true)
    }
  })
  const remove = useEvent((items) => open({ type: 'delete', items }))
  const add = useEvent(() => {
    setDrawer(false)
    open({ type: 'sourceForm' })
  })
  const menu = useEvent((e, type, item) =>
    open({ type, item, anchor: e.currentTarget.getBoundingClientRect() }),
  )
  const folder = useEvent((folder) => {
    setRoute((r) => ({ ...r, folder }))
    open(null)
  })
  const mark = useEvent(async (items, watched) => {
    let failed = 0
    for (const item of items) {
      if (api.controller.signal.aborted) return
      if (!!item.isWatched === watched) continue
      try {
        await api.playback(item, 'watched', { watched })
      } catch {
        failed++
      }
    }
    if (api.controller.signal.aborted) return
    toast(failed ? failed + ' 项更新失败，请刷新后重试' : '已更新 ' + items.length + ' 项观看状态', !!failed)
    reload()
  })
  const actions = useMemo(
    () => ({
      play,
      remove,
      add,
      menu,
      job,
      folder,
      mark,
      section: (section) => navigate({ section }),
      source: (source) => navigate({ source }),
      series: (show, season) =>
        navigate({ series: show.id, season: season || show.seasons?.[0] || 1 }, !!season),
      mode: (mode) => {
        setRoute((r) => ({ ...r, mode, folder: '' }))
        try {
          localStorage.setItem('lumina.web.viewMode', mode)
        } catch {}
      },
    }),
    [play, remove, add, menu, job, folder, navigate, mark],
  )
  useEffect(() => {
    if (
      lib &&
      ((route.series && !lib.series.some((x) => x.id === route.series)) ||
        (route.source && !lib.bySource.has(route.source) && !lib.sources?.some((s) => s.id === route.source)))
    )
      navigate({}, true)
  }, [lib, route, navigate])
  useKey((e) => {
    if (token && (e.ctrlKey || e.metaKey) && e.shiftKey && e.key.toLowerCase() === 'l') {
      e.preventDefault()
      lock()
      return
    }
    if (e.key !== 'Escape' || cast || modal) return
    if (photo) setPhoto(null)
    else if (consoleState.open) consoleState.toggle()
    else if (drawer) setDrawer(false)
    else if (!playing) setSearch('')
  })
  const title = query
    ? '搜索结果'
    : route.section
      ? shelves.find(([key]) => key === route.section)?.[1] || '全部媒体'
      : route.series
        ? lib?.series.find((x) => x.id === route.series)?.title
        : lib?.sources?.find((s) => s.id === route.source)?.name || '首页'
  useEffect(() => {
    document.title = token
      ? '隐私空间 · Lumina'
      : playing
        ? playing.item.title + ' · Lumina'
        : title && title !== '首页'
          ? title + ' · Lumina'
          : 'Lumina · 局域网影音中心'
  }, [token, playing, title])
  const ui = {
    api,
    lib,
    info,
    token,
    lock,
    toast,
    reload,
    actions,
    navigate,
    route,
    title,
    search,
    setSearch,
    drawer,
    setDrawer,
    modal,
    open,
    close,
    consoleState,
    canCast,
    active,
    showCast,
    photo,
    setPhoto,
  }
  return (
    <>
      <Shell {...ui}>
        <Library
          lib={lib}
          route={route}
          actions={actions}
          error={error}
          retry={reload}
          query={query}
          privateMode={!!token}
        />
      </Shell>
      {playing && <Player {...{ api, lib, playing, back, play, canCast, showCast, player }} />}
      <Lightbox {...ui} />
      {modal?.type === 'pin' ? (
        <Pin close={close} unlock={(t) => unlock(t, modal.target)} />
      ) : (
        modal && <Dialog key={modal.type} {...ui} />
      )}
      <Console {...ui} />
      {cast && <Cast {...cast} api={api} close={() => setCast(null)} onStatus={setActive} />}
      <div
        className={'toast-bar' + (message ? ' show' : '') + (message?.err ? ' err' : '')}
        id="toastBar"
        role="status"
      >
        {message?.text}
      </div>
    </>
  )
}
