import { useState, useEffect, useRef } from 'react'
import { useEvent } from './api'
const icons = {
  home: 'M3 10 12 3 21 10V21H15V14H9V21H3Z',
  library: 'M3 4H8V20H3Z M11 4H14V20H11Z M17 5L20 4 23 19 20 20Z',
  search: 'M17 10A7 7 0 1 1 3 10A7 7 0 1 1 17 10 M15 15L21 21',
  favorites: 'M12 21L4 13C-3 5 7-1 12 6C17-1 27 5 20 13Z',
  more: 'M4 12H5M11.5 12H12.5M19 12H20',
  source: 'M2 6Q2 4 4 4H9L12 7H20Q22 7 22 9V18Q22 20 20 20H4Q2 20 2 18Z',
  later: 'M21 12A9 9 0 1 1 3 12A9 9 0 1 1 21 12 M12 7V12L16 14',
}
function NavIcon({ name = 'source' }) {
  return (
    <svg
      viewBox="0 0 24 24"
      aria-hidden="true"
      style={{
        fill: 'none',
        stroke: 'currentColor',
        strokeWidth: name === 'more' ? 3 : 1.8,
        strokeLinejoin: 'round',
        strokeLinecap: 'round',
      }}
    >
      <path d={icons[name]} />
    </svg>
  )
}
export function Shell({
  token,
  idleMinutes,
  updateIdle,
  offline,
  info,
  api,
  lib,
  drawer,
  setDrawer,
  open,
  lock,
  canCast,
  active,
  showCast,
  navigate,
  returnToBrowse,
  title,
  actions,
  route,
  consoleState,
  search,
  setSearch,
  children,
  toast,
  reload,
}) {
  const searchBox = useRef(null)
  const [focused, setFocused] = useState(false)
  const currentTab =
    search.trim() || focused
      ? 'search'
      : ['favorites', 'later'].includes(route.section)
        ? 'favorites'
        : route.section || route.source || route.series
          ? 'library'
          : 'home'
  const activeTab = drawer ? 'more' : currentTab
  const destinations = [
    ['home', '首页', () => navigate()],
    ['library', '媒体库', () => actions.section('sources')],
    ['search', '搜索', () => searchBox.current.focus()],
    ...(!token ? [['favorites', '收藏', () => actions.section('favorites')]] : []),
    ['more', '更多', () => setDrawer(true)],
  ]
  const busy = consoleState.data.tasks?.find((t) => t.isActive)
  async function clearHistory() {
    if (!confirm('确定清空当前空间的全部观看进度？')) return
    try {
      await api.request('/clear-progress', {})
      reload()
      toast('观看进度已清空')
    } catch (e) {
      toast(e.message, true)
    }
  }
  return (
    <div id="appRoot" className={token ? 'app private-mode' : 'app'}>
      <div
        id="sidebarBackdrop"
        onClick={() => setDrawer(false)}
        className={drawer ? 'sidebar-backdrop open' : 'sidebar-backdrop'}
      ></div>
      <aside id="sidebar" className={drawer ? 'sidebar open' : 'sidebar'}>
        <div className="brand">
          <div className="brand-mark">
            <svg viewBox="0 0 24 24">
              <path d="M8 5v14l11-7z" />
            </svg>
          </div>
          <div>
            <div className="brand-title">Lumina</div>
            <div className="brand-sub" id="serverHostSub">
              {token ? '隐私空间' : info?.hostName}
            </div>
          </div>
        </div>

        <div
          className={currentTab === 'home' ? 'nav-item active' : 'nav-item'}
          data-nav="home"
          onClick={() => navigate()}
        >
          <svg viewBox="0 0 24 24" fill="currentColor">
            <path d="M10 20v-6h4v6h5v-8h3L12 3 2 12h3v8z" />
          </svg>
          <span>首页</span>
        </div>

        {['sources', ...(!token ? ['favorites', 'later'] : [])].map((key, i) => (
          <button
            key={key}
            className={'nav-item nav-add-btn' + (route.section === key ? ' active' : '')}
            onClick={() => actions.section(key)}
          >
            <NavIcon name={key === 'sources' ? 'library' : key} />
            {['媒体库', '收藏', '稍后观看'][i]}
          </button>
        ))}
        <div className="nav-section">我的媒体库</div>
        <div id="sourceNavList">
          {lib?.sources?.map((s) => (
            <div
              key={s.id}
              data-source-id={s.id}
              className={'nav-item' + (s.id === route.source ? ' active' : '')}
              onClick={() => actions.source(s.id)}
            >
              <NavIcon />
              <span style={{ overflow: 'hidden', textOverflow: 'ellipsis', whiteSpace: 'nowrap', flex: 1 }}>
                {s.name}
                {!token && info?.scanWarnings?.[s.id] && (
                  <small className="scan-warning">{info.scanWarnings[s.id]}</small>
                )}
              </span>
              <span className="nav-meta">{s.kind}</span>
              <button
                type="button"
                className="src-more-btn"
                data-src-more={s.id}
                aria-label="管理媒体库"
                onClick={(e) => {
                  e.stopPropagation()
                  actions.menu(e, 'source', s)
                }}
              >
                •••
              </button>
            </div>
          ))}
        </div>
        <button className="nav-item nav-add-btn" id="addSourceSideBtn" onClick={actions.add} type="button">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2.2" strokeLinecap="round">
            <circle cx="12" cy="12" r="9" />
            <line x1="12" y1="8" x2="12" y2="16" />
            <line x1="8" y1="12" x2="16" y2="12" />
          </svg>
          <span id="addSourceSideLabel">{token ? '添加隐私媒体库…' : '添加媒体库…'}</span>
        </button>

        <div className="mobile-tools">
          <button
            onClick={() => {
              setDrawer(false)
              actions.job('/scan')
            }}
          >
            刷新全部
          </button>
          <button
            onClick={() => {
              setDrawer(false)
              actions.job('/scrape')
            }}
          >
            更新媒体信息
          </button>
          <button
            onClick={() => {
              setDrawer(false)
              open({ type: 'manage' })
            }}
          >
            管理媒体库
          </button>
        </div>
        {token && (
          <label className="nav-item">
            闲置后自动锁定
            <select className="hud-select" value={idleMinutes} onChange={(e) => updateIdle(+e.target.value)}>
              {[1, 5, 15].map((n) => (
                <option key={n} value={n}>
                  {n} 分钟
                </option>
              ))}
            </select>
          </label>
        )}
        <div className="sidebar-footer">
          <button className="clear-priv-btn" id="clearPrivProgressBtn" onClick={clearHistory}>
            {token ? '清空隐私观看进度' : '清空观看进度'}
          </button>
        </div>
      </aside>

      <main className="main">
        <header className="topbar">
          <button
            className="icon-btn mobile-menu-btn"
            id="mobileMenuBtn"
            onClick={() => setDrawer(!drawer)}
            title="菜单"
          >
            <svg
              width="16"
              height="16"
              viewBox="0 0 24 24"
              fill="none"
              stroke="currentColor"
              strokeWidth="2.2"
              strokeLinecap="round"
            >
              <line x1="4" y1="6" x2="20" y2="6" />
              <line x1="4" y1="12" x2="20" y2="12" />
              <line x1="4" y1="18" x2="20" y2="18" />
            </svg>
          </button>
          <div className="page-title" id="pageTitle">
            {search.trim() || route.series || route.section || route.source ? (
              <button className="back-btn" aria-label={`返回 · ${title}`} onClick={returnToBrowse}>
                <span aria-hidden="true">←</span> <span>{title}</span>
              </button>
            ) : (
              title
            )}
          </div>
          <div className="search-box">
            <svg
              width="14"
              height="14"
              viewBox="0 0 24 24"
              fill="none"
              stroke="rgba(255,255,255,0.55)"
              strokeWidth="2.2"
            >
              <circle cx="11" cy="11" r="8" />
              <path d="m21 21-4.3-4.3" />
            </svg>
            <input
              id="searchInput"
              ref={searchBox}
              onFocus={() => setFocused(true)}
              onBlur={() => setFocused(false)}
              value={search}
              onChange={(e) => setSearch(e.target.value)}
              type="search"
              placeholder="搜索媒体"
              aria-label="搜索影片、剧集或文件名"
            />
            <button
              id="searchClearBtn"
              className={'search-clear-btn' + (search ? ' show' : '')}
              onClick={() => {
                setSearch('')
                searchBox.current.focus()
              }}
              type="button"
              title="清空搜索"
              aria-label="清空搜索"
            >
              ✕
            </button>
          </div>
          <button
            className="icon-btn"
            id="privateKeyBtn"
            style={{ display: token || info?.webPrivateEnabled === false ? 'none' : 'grid' }}
            onClick={() => open({ type: 'pin' })}
            title="隐私空间"
          >
            <svg
              width="15"
              height="15"
              viewBox="0 0 24 24"
              fill="none"
              stroke="currentColor"
              strokeWidth="2"
              strokeLinecap="round"
              strokeLinejoin="round"
            >
              <circle cx="7.5" cy="15.5" r="5.5" />
              <path d="m21 2-9.6 9.6" />
              <path d="m15.5 7.5 3 3L22 7l-3-3" />
            </svg>
          </button>
          <button
            className="lock-pill"
            id="privateLockBtn"
            style={{ display: token ? 'inline-flex' : 'none' }}
            onClick={lock}
            title="立即锁定并退出隐私空间 (Ctrl/⌘+Shift+L)"
          >
            <svg
              width="13"
              height="13"
              viewBox="0 0 24 24"
              fill="none"
              stroke="currentColor"
              strokeWidth="2.2"
              strokeLinecap="round"
              strokeLinejoin="round"
            >
              <rect x="3" y="11" width="18" height="11" rx="2" />
              <path d="M7 11V7a5 5 0 0 1 9.9-1" />
            </svg>
            <span>锁定</span>
          </button>
          <button
            className="cast-status-pill"
            id="webCastPill"
            style={{ display: active && canCast ? 'inline-flex' : 'none' }}
            onClick={() => showCast(null)}
            type="button"
            title="控制投屏"
            aria-label={`控制投屏 · ${active}`}
          >
            <svg
              width="13"
              height="13"
              viewBox="0 0 24 24"
              fill="none"
              stroke="currentColor"
              strokeWidth="2"
              strokeLinecap="round"
              strokeLinejoin="round"
            >
              <path d="M5 17H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h16a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2h-1" />
              <polygon points="12 15 17 21 7 21 12 15" />
            </svg>
            <span id="webCastPillLabel">投屏中 · {active}</span>
          </button>
          <button
            id="consoleBtn"
            className={'icon-btn console-trigger-btn' + (busy ? ' busy' : '')}
            onClick={consoleState.toggle}
            type="button"
            title="控制台：内存、网络与任务队列"
          >
            <svg
              width="15"
              height="15"
              viewBox="0 0 24 24"
              fill="none"
              stroke="currentColor"
              strokeWidth="2"
              strokeLinecap="round"
              strokeLinejoin="round"
            >
              <polyline points="22 12 18 12 15 21 9 3 6 12 2 12" />
            </svg>
            <span className="console-trigger-label" id="consoleBtnLabel">
              {busy?.shortLabel}
              {busy?.totalUnits > 0 && (
                <span>
                  {' '}
                  {busy.completedUnits}/{busy.totalUnits}
                </span>
              )}
            </span>
          </button>
          <button
            className="icon-btn"
            id="scrapeBtn"
            onClick={() => actions.job('/scrape')}
            title="更新媒体信息"
          >
            <svg
              width="15"
              height="15"
              viewBox="0 0 24 24"
              fill="none"
              stroke="currentColor"
              strokeWidth="2"
              strokeLinecap="round"
              strokeLinejoin="round"
            >
              <path d="m12 3-1.9 5.8a2 2 0 0 1-1.3 1.3L3 12l5.8 1.9a2 2 0 0 1 1.3 1.3L12 21l1.9-5.8a2 2 0 0 1 1.3-1.3L21 12l-5.8-1.9a2 2 0 0 1-1.3-1.3L12 3z" />
            </svg>
          </button>
          <button
            className="icon-btn"
            id="refreshBtn"
            onClick={() => actions.job('/scan')}
            title="刷新媒体库"
          >
            <svg
              width="15"
              height="15"
              viewBox="0 0 24 24"
              fill="none"
              stroke="currentColor"
              strokeWidth="2.2"
            >
              <path d="M21 12a9 9 0 1 1-2.64-6.36L21 8" />
              <path d="M21 3v5h-5" />
            </svg>
          </button>
          <button
            className="add-lib-btn"
            id="addSourceTopBtn"
            onClick={actions.add}
            type="button"
            title="添加媒体库"
          >
            <svg
              width="14"
              height="14"
              viewBox="0 0 24 24"
              fill="none"
              stroke="currentColor"
              strokeWidth="2.4"
              strokeLinecap="round"
            >
              <line x1="12" y1="5" x2="12" y2="19" />
              <line x1="5" y1="12" x2="19" y2="12" />
            </svg>
            <span id="addSourceTopLabel">{token ? '添加隐私媒体库' : '添加媒体库'}</span>
          </button>
        </header>
        {offline && (
          <button className="reconnect" onClick={reload}>
            Mac 连接中断，正在重连 · 立即重试
          </button>
        )}
        {children}
        <nav className="mobile-nav" id="mobileNav" aria-label="主导航">
          {destinations.map(([name, label, action]) => (
            <button
              key={name}
              data-tab={name}
              aria-current={activeTab === name ? 'page' : undefined}
              className={'mobile-nav-item' + (activeTab === name ? ' active' : '')}
              onClick={action}
            >
              <NavIcon name={name} />
              <span>{label}</span>
            </button>
          ))}
        </nav>
      </main>
    </div>
  )
}
export function useConsole(api, enabled, reload, toast) {
  const [open, setOpen] = useState(false),
    [data, setData] = useState({}),
    [tick, setTick] = useState(0)
  const active = useRef(false),
    checkAgain = useRef(0)
  const poll = useEvent(() => {
    if (!api.controller.signal.aborted) {
      checkAgain.current = 3
      setTick((t) => t + 1)
    }
  })
  useEffect(() => {
    if (!enabled) return
    const c = new AbortController()
    let timer
    async function run() {
      try {
        const response = await api.request('/console', undefined, c.signal)
        if (c.signal.aborted) return
        setData(response)
        // Registration may lag the scan acknowledgement. Wait through a few idle polls.
        if (response.hasActiveTasks) checkAgain.current = 0
        else if (active.current || (checkAgain.current > 0 && --checkAgain.current === 0)) reload()
        active.current = !!response.hasActiveTasks
      } catch {
        if (c.signal.aborted) return
        if (checkAgain.current > 0 && --checkAgain.current === 0) reload()
      }
      if (open || active.current || checkAgain.current > 0) timer = setTimeout(run, 1500)
    }
    if (tick) timer = setTimeout(run, 350)
    else run()
    return () => {
      c.abort()
      clearTimeout(timer)
    }
  }, [api, enabled, open, tick, reload])
  async function act(path) {
    try {
      await api.request(path, {})
      poll()
    } catch (e) {
      toast(e.message, true)
    }
  }
  useEffect(() => {
    if (!open) return
    function outside(e) {
      if (!e.target.closest('#consolePopover,#consoleBtn')) setOpen(false)
    }
    document.addEventListener('pointerdown', outside)
    return () => document.removeEventListener('pointerdown', outside)
  }, [open])
  return { open, data, poll, toggle: () => setOpen((v) => !v), act }
}

export function Console({ consoleState: { open, data, toggle, act }, token }) {
  if (!open) return null
  const { tasks = [], memory = {}, runtime: r = {}, hasActiveTasks: active } = data
  return (
    <div className="console-popover open" id="consolePopover">
      <div className="console-head">
        <div className="console-head-title">控制台 {token ? '· 隐私空间' : ''}</div>
        <button className="pin-close" style={{ position: 'static' }} onClick={toggle}>
          ✕
        </button>
      </div>
      <div className="console-box">
        <div className="console-mem-row">
          <div>
            内存占用<div className="console-mem-val">{memory.appFormatted}</div>
          </div>
          <button className="console-pill-btn" onClick={() => act('/console/trim-memory')}>
            释放缓存
          </button>
        </div>
        <div className="console-bar" title="内存占用（刻度 1 GiB）">
          <div
            className="console-bar-fill"
            style={{ width: Math.min(100, (100 * (memory.appBytes || 0)) / 1073741824) + '%' }}
          />
        </div>
        <div className="console-metrics">
          {[
            ['网络速率', r.networkFormatted],
            ['硬件转码', r.transcodeLabel],
            ['网页服务', r.webServiceLabel],
            ['电源策略', r.powerLabel],
          ].map(([k, v]) => (
            <div key={k} className="console-metric">
              <span className="console-k">{k}</span>
              <span className="console-v">{v || '—'}</span>
            </div>
          ))}
        </div>
      </div>
      <div className="console-sec-head">
        任务队列
        {!!tasks.length && (
          <button className="console-link-btn" onClick={() => act(active ? '/tasks/cancel' : '/tasks/clear')}>
            {active ? '取消' : '清空'}
          </button>
        )}
      </div>
      <div className="console-task-list" id="consoleTaskList">
        {tasks.length
          ? tasks.map((t, i) => (
              <div key={t.id || i} className={'console-task' + (t.isActive ? ' active' : '')}>
                <div className="console-task-top">
                  <span className="console-task-title">{t.title}</span>
                  {t.statusLabel}{' '}
                  {t.totalUnits > 0 && (
                    <span>
                      {t.completedUnits}/{t.totalUnits}
                    </span>
                  )}
                </div>
                {t.isActive && (
                  <div className="console-bar">
                    <div className="console-bar-fill" style={{ width: (t.progress || 0) * 100 + '%' }} />
                  </div>
                )}
                <div className="console-task-detail">{t.detail}</div>
              </div>
            ))
          : '当前无运行任务'}
      </div>
    </div>
  )
}
