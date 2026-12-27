(() => {
  const PRIVATE_TOKEN_KEY = 'lumina.web.private.token';

  const state = {
    info: null,
    lib: null,
    isPrivate: false,
    privateToken: sessionStorage.getItem(PRIVATE_TOKEN_KEY) || '',
    nav: 'home',
    sourceId: null,
    sourceViewMode: localStorage.getItem('lumina.web.viewMode') || 'flat', // 'flat' | 'folders'
    sourceFolderPath: '',
    selectedSeries: null,
    selectedSeason: 1,
    search: '',
    playingItem: null,
    streamOffset: 0,
    isTranscoded: true,
    progressTimer: null,
    currentSubtitles: [],
    hasInternalBack: false,
    pendingPrivatePath: null
  };

  const $ = (id) => document.getElementById(id);
  const videoEl = $('videoEl');

  // Probe hardware/native HEVC (hvc1) 8-bit Main & 10-bit Main10 capability once per browser session.
  // Allows 4K HEVC MP4 direct play & MKV lossless remux (~0% CPU) on Safari, iOS, macOS, Chrome/Edge 107+,
  // with automatic 1-shot fallback to H.264 VideoToolbox transcode if an item uses `hev1` or an unsupported profile.
  const browserHEVCCaps = (() => {
    try {
      const testVid = document.createElement('video');
      const probe = (codec) => {
        const canVideo = testVid.canPlayType(`video/mp4; codecs="${codec}"`);
        if (canVideo !== 'probably' && canVideo !== 'maybe') return false;
        if (typeof MediaSource !== 'undefined' && typeof MediaSource.isTypeSupported === 'function') {
          return MediaSource.isTypeSupported(`video/mp4; codecs="${codec}"`);
        }
        return canVideo === 'probably';
      };
      const main8 = probe('hvc1.1.6.L153.B0');
      const main10 = probe('hvc1.2.4.L153.B0');
      return { main8: main8 || main10, main10 };
    } catch {
      return { main8: false, main10: false };
    }
  })();

  function browserSupportsHEVCFor(item) {
    if (!item) return false;
    const isHDR = !!(item.hdrType && item.hdrType.length > 0);
    return isHDR ? browserHEVCCaps.main10 : browserHEVCCaps.main8;
  }

  function itemSupportsDirectPlay(item) {
    if (!item) return false;
    return !!(item.directPlayable || (browserSupportsHEVCFor(item) && item.directPlayableHEVC));
  }

  function itemSupportsRemux(item) {
    if (!item || itemSupportsDirectPlay(item)) return false;
    return !!(item.remuxable || (browserSupportsHEVCFor(item) && item.remuxableHEVC));
  }

  // --- Global Frontend Error Boundary & Toast Feedback ---
  let toastTimer = null;
  function showToast(msg, isError = false) {
    const el = $('toastBar');
    if (!el) return;
    el.textContent = msg;
    el.classList.toggle('err', isError);
    el.classList.add('show');
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => el.classList.remove('show'), isError ? 3600 : 2200);
  }
  window.addEventListener('error', (e) => {
    if (e?.message && !String(e.message).includes('ResizeObserver')) {
      showToast('页面出现异常，请刷新重试', true);
    }
  });
  window.addEventListener('unhandledrejection', (e) => {
    if (e?.reason?.name === 'AbortError') return;
    showToast('请求异常，请检查 Mac 服务是否在线', true);
  });

  // --- History API SPA Router (/watch/:id, /series/:id, /movies, /shows, /home-media, /library/:id, /private/...) ---
  function routePrefix() {
    return state.isPrivate ? '/private' : '';
  }

  function buildCurrentBrowsePath() {
    const p = routePrefix();
    if (state.selectedSeries) {
      const sQuery = state.selectedSeason > 1 ? `?s=${state.selectedSeason}` : '';
      return `${p}/series/${encodeURIComponent(state.selectedSeries)}${sQuery}`;
    }
    if (state.nav === 'source' && state.sourceId) return `${p}/library/${encodeURIComponent(state.sourceId)}`;
    return p || '/';
  }

  function buildWatchPath(itemId) {
    return `${routePrefix()}/watch/${encodeURIComponent(itemId)}`;
  }

  function syncDocumentTitle() {
    if (state.playingItem) {
      const it = state.playingItem;
      const needEp = it.episodeCode && !(it.title || '').includes(it.episodeCode);
      const t = needEp ? `${it.title} · ${it.episodeCode}` : it.title;
      document.title = `${t} · Lumina`;
    } else if (state.selectedSeries && state.lib) {
      const s = (state.lib.series || []).find(g => g.id === state.selectedSeries);
      document.title = s ? `${s.title} · Lumina` : 'Lumina · 局域网影音中心';
    } else {
      document.title = state.isPrivate ? '隐私空间 · Lumina' : 'Lumina · 局域网影音中心';
    }
  }

  function pushRoute(path, replace = false) {
    // Privacy Zero-History: while in Private Space, NEVER push item IDs or subpaths into browser history!
    if (state.isPrivate) {
      if (window.location.pathname !== '/private' || window.location.search) {
        history.replaceState({ lumina: true, priv: true }, '', '/private');
      }
      syncDocumentTitle();
      return;
    }
    const cur = window.location.pathname + window.location.search;
    if (cur === path) {
      syncDocumentTitle();
      return;
    }
    if (replace) {
      history.replaceState({ lumina: true }, '', path);
    } else {
      state.hasInternalBack = true;
      history.pushState({ lumina: true }, '', path);
    }
    syncDocumentTitle();
  }

  function parseRouteLocation(pathname, search) {
    let rawPath = pathname || '/';
    let wantsPrivate = false;
    if (rawPath === '/private' || rawPath.startsWith('/private/')) {
      wantsPrivate = true;
      rawPath = rawPath.slice('/private'.length) || '/';
    }
    const segs = rawPath.split('/').filter(Boolean).map(s => {
      try { return decodeURIComponent(s); } catch { return s; }
    });
    const params = new URLSearchParams(search || '');
    return { wantsPrivate, segs, params };
  }

  function applyRouteFromLocation(fromPopState = false) {
    if (!state.lib) return;
    const { wantsPrivate, segs, params } = parseRouteLocation(window.location.pathname, window.location.search);

    // If URL targets /private/... while not unlocked, prompt 4-digit PIN first (zero private data leakage)
    if (wantsPrivate && !state.isPrivate) {
      if (state.info?.webPrivateEnabled !== false) {
        state.pendingPrivatePath = window.location.pathname + window.location.search;
        openPinModal();
      } else {
        pushRoute('/', true);
      }
      renderMain();
      return;
    }

    // Watch route: /watch/<itemId> or /private/watch/<itemId>
    if (segs[0] === 'watch' && segs[1]) {
      const targetId = segs[1];
      const item = (state.lib.allItems || []).find(i => i.id.toLowerCase() === targetId.toLowerCase());
      if (item && item.mediaKind !== 'photo') {
        const tParam = params.has('t') ? Number(params.get('t')) : null;
        if (state.playingItem && state.playingItem.id === item.id && $('playerOverlay').classList.contains('open')) {
          syncDocumentTitle();
          return;
        }
        renderMain();
        openPlayer(item, false, { updateUrl: false, explicitStartSec: (tParam !== null && !Number.isNaN(tParam)) ? tParam : null });
        syncDocumentTitle();
        return;
      }
      // Item not found -> gracefully fall back to home
      pushRoute(routePrefix() || '/', true);
    }

    // Non-watch route: close player if currently open
    if ($('playerOverlay').classList.contains('open')) {
      closePlayer({ updateUrl: false, reloadLibrary: fromPopState });
    }

    state.selectedSeries = null;
    state.sourceId = null;
    if (segs[0] === 'library' && segs[1]) {
      state.nav = 'source';
      state.sourceId = segs[1];
    } else if (segs[0] === 'series' && segs[1]) {
      const series = (state.lib.series || []).find(g => g.id === segs[1]);
      if (series) {
        state.nav = 'home';
        state.selectedSeries = series.id;
        const sParam = Number(params.get('s'));
        state.selectedSeason = (sParam && series.seasons.includes(sParam)) ? sParam : (series.seasons?.[0] || 1);
      } else {
        state.nav = 'home';
      }
    } else {
      state.nav = 'home';
    }
    updateNavHighlight();
    renderMain();
    syncDocumentTitle();
  }

  function esc(str) {
    return String(str ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
  }
  function fmtTime(sec) {
    sec = Math.max(0, Math.floor(sec || 0));
    const h = Math.floor(sec / 3600), m = Math.floor((sec % 3600) / 60), s = sec % 60;
    return h > 0 ? `${h}:${String(m).padStart(2,'0')}:${String(s).padStart(2,'0')}` : `${m}:${String(s).padStart(2,'0')}`;
  }

  function apiHeaders(extra = {}) {
    const h = Object.assign({}, extra);
    if (state.isPrivate && state.privateToken) {
      h['X-Lumina-Private-Token'] = state.privateToken;
    }
    return h;
  }

  function updateSpaceChrome() {
    $('appRoot').classList.toggle('private-mode', state.isPrivate);
    const webPrivOn = state.info?.webPrivateEnabled !== false;
    $('privateKeyBtn').style.display = (!state.isPrivate && webPrivOn) ? 'grid' : 'none';
    $('privateLockBtn').style.display = state.isPrivate ? 'inline-flex' : 'none';
    $('clearPrivProgressBtn').textContent = state.isPrivate ? '清理隐私进度' : '清理观看进度';
    if ($('addSourceTopLabel')) $('addSourceTopLabel').textContent = state.isPrivate ? '添加隐私库' : '添加媒体库';
    if ($('addSourceSideLabel')) $('addSourceSideLabel').textContent = state.isPrivate ? '添加隐私媒体库...' : '添加媒体库...';
    if (state.info) {
      $('serverHostSub').textContent = state.isPrivate
        ? '隐私空间'
        : (state.info.hostName || '');
    }
  }

  /// Hydrates deduplicated `/api/library` payload (`allItems` + UUID index arrays) into fast O(1) lookup structures.
  function hydrateLibrary(raw) {
    if (!raw) return raw;
    const allItems = raw.allItems || [];
    const byId = new Map();
    const bySource = new Map();
    for (const item of allItems) {
      byId.set(item.id, item);
      if (!bySource.has(item.sourceId)) bySource.set(item.sourceId, []);
      bySource.get(item.sourceId).push(item);
    }
    const resolveList = (ids, fallback) => Array.isArray(ids)
      ? ids.map(id => byId.get(id)).filter(Boolean)
      : (fallback || []);

    const series = (raw.series || []).map(s => ({
      ...s,
      episodes: Array.isArray(s.episodeIds)
        ? s.episodeIds.map(id => byId.get(id)).filter(Boolean)
        : (s.episodes || [])
    }));

    return {
      ...raw,
      allItems,
      byId, bySource,
      hero: raw.heroId ? byId.get(raw.heroId) : (raw.hero || null),
      continueWatching: resolveList(raw.continueWatchingIds, raw.continueWatching),
      recentlyAdded: resolveList(raw.recentlyAddedIds, raw.recentlyAdded),
      movies: resolveList(raw.movieIds, raw.movies),
      homeMedia: resolveList(raw.homeMediaIds, raw.homeMedia),
      series
    };
  }

  let libraryRequest = 0;
  let spaceEpoch = 0;
  function scheduleLibraryRefresh(epoch, delay, forceInfo = false) {
    setTimeout(() => {
      if (epoch === spaceEpoch) loadAll(false, forceInfo);
    }, delay);
  }

  async function loadAll(applyRoute = false, forceInfo = false) {
    const request = ++libraryRequest;
    try {
      if (!state.info || applyRoute || forceInfo) {
        const infoRes = await fetch('/api/info');
        if (!infoRes.ok) throw new Error(`HTTP ${infoRes.status}`);
        const info = await infoRes.json();
        if (request !== libraryRequest) return;
        state.info = info;
        if (!state.isPrivate) updateWebCastPill(info.castActiveTitle, info.castActiveDevice);
      }

      // Re-validate sessionStorage private token on refresh (closing browser/tab clears sessionStorage!)
      if (state.privateToken && state.info.webPrivateEnabled !== false) {
        const libRes = await fetch('/api/private/library', { headers: { 'X-Lumina-Private-Token': state.privateToken } });
        const raw = libRes.ok ? await libRes.json() : null;
        if (request !== libraryRequest) return;
        if (raw) {
          state.isPrivate = true;
          state.lib = hydrateLibrary(raw);
        } else {
          clearPrivateView();
        }
      } else if (state.privateToken || state.isPrivate) {
        clearPrivateView();
      }

      if (!state.isPrivate) {
        const libRes = await fetch('/api/library');
        if (!libRes.ok) throw new Error(`HTTP ${libRes.status}`);
        const raw = await libRes.json();
        if (request !== libraryRequest) return;
        state.lib = hydrateLibrary(raw);
      }

      updateSpaceChrome();
      renderSourceSidebar();
      if (applyRoute) {
        applyRouteFromLocation(false);
        refreshConsole(true, false);
      } else {
        renderMain();
        syncDocumentTitle();
      }
    } catch {
      if (request !== libraryRequest) return;
      disposeLists();
      $('content').innerHTML = `
        <div class="empty">
          <div style="margin-bottom:14px;">无法连接 Mac 端 Lumina 服务，请确认设备未休眠且在同一局域网</div>
          <button class="btn-primary" id="retryLoadAllBtn" type="button">重新连接</button>
        </div>`;
      const btn = $('retryLoadAllBtn');
      if (btn) btn.onclick = () => loadAll(applyRoute);
    }
  }

  function closeMobileDrawer() {
    $('sidebar')?.classList.remove('open');
    $('sidebarBackdrop')?.classList.remove('open');
  }

  function renderSourceSidebar() {
    const el = $('sourceNavList');
    el.innerHTML = (state.lib?.sources || []).map(s => `
      <div class="nav-item ${state.nav === 'source' && state.sourceId === s.id ? 'active' : ''}" data-source-id="${s.id}">
        <svg viewBox="0 0 24 24" fill="currentColor"><path d="M2 20h20v-4H2v4zm2-3h2v2H4v-2zM2 4v4h20V4H2zm4 3H4V5h2v2zm-4 7h20v-4H2v4zm2-3h2v2H4v-2z"/></svg>
        <span style="overflow:hidden;text-overflow:ellipsis;white-space:nowrap;flex:1;">${esc(s.name)}</span>
        <span class="nav-meta">${esc(s.kind)}</span>
        <button class="src-more-btn" type="button" data-src-more="${s.id}" title="管理媒体库" aria-label="管理媒体库">
          <svg width="13" height="13" viewBox="0 0 24 24" fill="currentColor"><circle cx="5" cy="12" r="2"/><circle cx="12" cy="12" r="2"/><circle cx="19" cy="12" r="2"/></svg>
        </button>
      </div>
    `).join('');
    el.querySelectorAll('[data-src-more]').forEach(btn => {
      btn.onclick = (e) => {
        e.stopPropagation();
        const src = (state.lib.sources || []).find(s => s.id === btn.dataset.srcMore);
        if (src) openSourceMenu(src, btn);
      };
    });
    el.querySelectorAll('[data-source-id]').forEach(node => {
      node.onclick = () => {
        state.nav = 'source';
        state.sourceId = node.dataset.sourceId;
        state.sourceFolderPath = '';
        state.selectedSeries = null;
        state.search = '';
        $('searchInput').value = '';
        syncSearchClearButton();
        closeMobileDrawer();
        pushRoute(buildCurrentBrowsePath());
        updateNavHighlight();
        renderMain();
      };
    });
    renderMobileNav();
  }

  function renderMobileNav() {
    const nav = $('mobileNav');
    if (!nav) return;
    const sources = (state.lib?.sources || []).slice(0, 4);
    const homeActive = state.nav === 'home';
    let html = `
      <button class="mobile-nav-item ${homeActive ? 'active' : ''}" data-mobile-home="1" type="button">
        <svg viewBox="0 0 24 24" fill="currentColor"><path d="M10 20v-6h4v6h5v-8h3L12 3 2 12h3v8z"/></svg>
        <span>首页</span>
      </button>`;
    for (const s of sources) {
      const isActive = state.nav === 'source' && state.sourceId === s.id;
      html += `
        <button class="mobile-nav-item ${isActive ? 'active' : ''}" data-mobile-source="${s.id}" type="button">
          <svg viewBox="0 0 24 24" fill="currentColor"><path d="M10 4H4a2 2 0 0 0-2 2v12a2 2 0 0 0 2 2h16a2 2 0 0 0 2-2V8a2 2 0 0 0-2-2h-8l-2-2z"/></svg>
          <span>${esc(s.name)}</span>
        </button>`;
    }
    if (!sources.length) {
      html += `
        <button class="mobile-nav-item" data-mobile-add="1" type="button">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round"><circle cx="12" cy="12" r="9"/><line x1="12" y1="8" x2="12" y2="16"/><line x1="8" y1="12" x2="16" y2="12"/></svg>
          <span>添加媒体库</span>
        </button>`;
    }
    nav.innerHTML = html;
    const homeBtn = nav.querySelector('[data-mobile-home]');
    if (homeBtn) {
      homeBtn.onclick = () => {
        state.nav = 'home';
        state.sourceId = null;
        state.sourceFolderPath = '';
        state.selectedSeries = null;
        state.search = '';
        $('searchInput').value = '';
        syncSearchClearButton();
        closeMobileDrawer();
        pushRoute(buildCurrentBrowsePath());
        updateNavHighlight();
        renderMain();
      };
    }
    nav.querySelectorAll('[data-mobile-source]').forEach(btn => {
      btn.onclick = () => {
        state.nav = 'source';
        state.sourceId = btn.dataset.mobileSource;
        state.sourceFolderPath = '';
        state.selectedSeries = null;
        state.search = '';
        $('searchInput').value = '';
        syncSearchClearButton();
        closeMobileDrawer();
        pushRoute(buildCurrentBrowsePath());
        updateNavHighlight();
        renderMain();
      };
    });
    const addBtn = nav.querySelector('[data-mobile-add]');
    if (addBtn) addBtn.onclick = openAddSourceModal;
  }

  function updateNavHighlight() {
    document.querySelectorAll('.nav-item[data-nav]').forEach(n => {
      n.classList.toggle('active', n.dataset.nav === state.nav);
    });
    renderSourceSidebar();
  }

  function libraryCategoryCardHTML(src) {
    return `
      <div class="lib-card" data-open-source="${src.id}">
        ${src.thumbUrl ? `<img src="${src.thumbUrl}" loading="lazy" decoding="async" alt="" />` : ''}
        <div class="lib-card-grad"></div>
        <div class="lib-card-inner">
          <div class="lib-card-top">
            <span class="lib-cat-pill ${esc(src.contentType)}">${esc(src.contentTypeLabel || '媒体库')}</span>
            <span class="dur-pill">${esc(src.kind)}</span>
          </div>
          <div>
            <div class="lib-card-title">${esc(src.name)}</div>
            <div class="lib-card-sub">${src.itemCount || 0} 项内容</div>
          </div>
        </div>
      </div>
    `;
  }

  const comparePaths = new Intl.Collator(undefined, { numeric: true }).compare;
  // Keys belong to a single hydrated library. Replacing it drops its indexes too.
  const folderIndexes = new WeakMap();
  function buildFolderListing(items, currentPath) {
    let index = folderIndexes.get(items);
    if (!index) {
      index = new Map();
      const root = { files: [], children: new Map() };
      index.set('', root);
      const pathOf = item => item.relativePath || item.title || '';
      const sorted = [...items].sort((a, b) => comparePaths(pathOf(a), pathOf(b)));
      for (const item of sorted) {
        const segments = pathOf(item).split(/[\\/]+/).filter(Boolean);
        if (!segments.length) continue;
        let node = root, path = '';
        for (let i = 0; i < segments.length - 1; i++) {
          const name = segments[i];
          path = path ? path + '/' + name : name;
          if (!node.children.has(name)) {
            const child = { name, path, files: [], children: new Map(), items: [], downloadingCount: 0 };
            node.children.set(name, child);
            index.set(path, child);
          }
          node = node.children.get(name);
          node.items.push(item);
          if (item.thumbUrl && !node.fallback) node.fallback = item.thumbUrl;
          if (item.thumbUrl && !item.isDownloading && !node.cover) node.cover = item.thumbUrl;
        }
        node.files.push(item);
        if (node !== root && item.isDownloading) node.downloadingCount++;
      }
      folderIndexes.set(items, index);
    }
    const node = index.get(currentPath.replace(/\/+$/, ''));
    if (!node) return { folders: [], files: [] };
    if (!node.listing) {
      const folders = [...node.children.values()].sort((a, b) => comparePaths(a.path, b.path)).map(child => ({
        name: child.name, path: child.path, items: child.items, itemCount: child.items.length,
        subfolderCount: child.children.size, downloadingCount: child.downloadingCount,
        coverUrl: child.cover || child.fallback || '',
        singleItem: child.items.length === 1 && !child.children.size ? child.items[0] : null
      }));
      node.listing = { folders, files: node.files };
    }
    return node.listing;
  }

  let renderedFolderMap = new Map();
  let folderMenuTarget = null;

  function folderCardHTML(folder, scope) {
    const isAllDl = (folder.subfolderCount || 0) === 0 && folder.itemCount > 0 && (folder.downloadingCount || 0) >= folder.itemCount;
    const isPartialDl = (folder.downloadingCount || 0) > 0 && !isAllDl;
    const single = folder.singleItem || null;
    const folderKey = `${scope}::${folder.path}`;
    if (!single && scope !== 'allFoldersRoot' && folder.items?.length) {
      renderedFolderMap.set(folderKey, { folder, scope });
    }

    // Single-file folders (no subfolders) play directly on click!
    const dataAttrs = single
      ? `data-play-id="${single.id}" data-kind="${single.mediaKind}"`
      : `data-folder-path="${esc(folder.path)}" data-folder-scope="${scope}"`;

    let leftBadge = '';
    if (isAllDl) {
      leftBadge = `<span class="pill downloading">下载中</span>`;
    } else {
      leftBadge = `<span class="folder-badge"><svg width="11" height="11" viewBox="0 0 24 24" fill="currentColor"><path d="M10 4H4a2 2 0 0 0-2 2v12a2 2 0 0 0 2 2h16a2 2 0 0 0 2-2V8a2 2 0 0 0-2-2h-8l-2-2z"/></svg>文件夹</span>`;
      if (isPartialDl) {
        const dlLabel = (folder.subfolderCount || 0) === 0
          ? `下载中 ${folder.downloadingCount}/${folder.itemCount}`
          : `下载中 ${folder.downloadingCount}`;
        leftBadge += `<span class="pill downloading">${dlLabel}</span>`;
      }
    }

    const rightBadge = (single && single.formattedDuration)
      ? `<span class="dur-pill">${esc(single.formattedDuration)}</span>`
      : `<span class="dur-pill">${folder.itemCount} 项</span>`;

    const moreBtn = single
      ? `<button class="card-more-btn" type="button" data-more-id="${single.id}" title="更多操作" aria-label="更多操作"><svg width="13" height="13" viewBox="0 0 24 24" fill="currentColor"><circle cx="5" cy="12" r="2"/><circle cx="12" cy="12" r="2"/><circle cx="19" cy="12" r="2"/></svg></button>`
      : (scope !== 'allFoldersRoot' && folder.items?.length
          ? `<button class="card-more-btn" type="button" data-folder-more="${esc(folderKey)}" title="文件夹操作" aria-label="文件夹操作"><svg width="13" height="13" viewBox="0 0 24 24" fill="currentColor"><circle cx="5" cy="12" r="2"/><circle cx="12" cy="12" r="2"/><circle cx="19" cy="12" r="2"/></svg></button>`
          : '');

    const playHover = (single && single.mediaKind !== 'photo' && !isAllDl)
      ? `<div class="play-hover"><div class="play-circle"><svg viewBox="0 0 24 24"><path d="M8 5v14l11-7z"/></svg></div></div>`
      : '';

    const titleText = single ? single.title : folder.name;
    let subText = '';
    let subStyle = '';
    if (isAllDl) {
      subText = folder.itemCount === 1 ? '下载未完成' : `全部文件下载中（共 ${folder.itemCount} 项）`;
      subStyle = 'style="color:rgba(251,191,36,0.85);"';
    } else if (isPartialDl) {
      subText = `共 ${folder.itemCount} 个文件 · ${folder.downloadingCount} 个下载中`;
      subStyle = 'style="color:rgba(251,191,36,0.85);"';
    } else if (single) {
      subText = [single.year, single.resolutionBadge, single.videoCodec].filter(Boolean).join(' · ') || single.formattedFileSize || '';
    } else {
      subText = folder.subfolderCount > 0 ? `${folder.subfolderCount} 个子文件夹 · ${folder.itemCount} 个文件` : `共 ${folder.itemCount} 个文件`;
    }

    return `
      <div class="card" ${dataAttrs}>
        <div class="folder-tab-edge"></div>
        <div class="card-thumb ${folder.coverUrl ? '' : 'img-ready'}">
          ${folder.coverUrl ? `<img src="${folder.coverUrl}" loading="lazy" decoding="async" alt="" onload="this.classList.add('loaded');this.parentElement.classList.add('img-ready')" onerror="this.parentElement.classList.add('img-ready')" />` : ''}
          <div class="card-vignette"></div>
          <div class="card-top"><div style="display:flex;align-items:center;gap:5px;">${leftBadge}</div><div style="display:flex;align-items:center;gap:5px;">${rightBadge}${moreBtn}</div></div>
          ${playHover}
        </div>
        <div class="card-title">${esc(titleText)}</div>
        <div class="card-sub" ${subStyle}>${esc(subText)}</div>
      </div>
    `;
  }

  function breadcrumbsHTML(rootLabel, currentPath, scope) {
    const segs = currentPath ? currentPath.split('/').filter(Boolean) : [];
    const crumbs = [{ label: rootLabel, path: '' }];
    let acc = '';
    for (const s of segs) {
      acc = acc ? `${acc}/${s}` : s;
      crumbs.push({ label: s, path: acc });
    }
    return crumbs.map((c, idx) => {
      const isLast = idx === crumbs.length - 1;
      const sep = idx > 0 ? `<span style="color:var(--muted);">›</span>` : '';
      return `${sep}<button class="crumb-btn ${isLast ? 'current' : ''}" type="button" data-crumb-path="${esc(c.path)}" data-crumb-scope="${scope}">${esc(c.label)}</button>`;
    }).join('');
  }

  async function triggerScrape(sourceId = null, force = false) {
    const epoch = spaceEpoch;
    const prefix = state.isPrivate ? '/api/private' : '/api';
    const url = sourceId ? `${prefix}/sources/${sourceId}/scrape` : `${prefix}/scrape`;
    try {
      const res = await fetch(url, {
        method: 'POST',
        headers: apiHeaders({ 'Content-Type': 'application/json' }),
        body: JSON.stringify({ force })
      });
      if (epoch !== spaceEpoch) return;
      if (!res.ok) throw new Error();
      showToast('已开始刮削');
      refreshConsole(true, true);
      scheduleLibraryRefresh(epoch, 1800);
      scheduleLibraryRefresh(epoch, 5000);
    } catch {
      if (epoch !== spaceEpoch) return;
      showToast('刮削请求失败，请检查 Mac 服务', true);
    }
  }

  function mediaCardHTML(item) {
    const badges = [];
    if (item.isDownloading) badges.push(`<span class="pill downloading">下载中</span>`);
    if (item.resolutionBadge) badges.push(`<span class="pill ${item.resolutionBadge === '4K' ? 'accent' : ''}">${esc(item.resolutionBadge)}</span>`);
    if (item.hdrType) badges.push(`<span class="pill accent">${esc(item.hdrType)}</span>`);
    const watchedDot = item.isWatched ? `<span class="watched-badge">已看</span>` : '';
    const moreBtn = `<button class="card-more-btn" type="button" data-more-id="${item.id}" title="更多操作" aria-label="更多操作"><svg width="13" height="13" viewBox="0 0 24 24" fill="currentColor"><circle cx="5" cy="12" r="2"/><circle cx="12" cy="12" r="2"/><circle cx="19" cy="12" r="2"/></svg></button>`;
    const progress = item.isInProgress ? `<div class="progress-track"><div class="progress-fill" style="width:${Math.max(4, Math.round(item.progress * 100))}%"></div></div>` : '';
    const ep = item.episodeCode ? `<span class="dur-pill">${esc(item.episodeCode)}</span>` : '<span></span>';
    const dur = item.formattedDuration ? `<span class="dur-pill">${esc(item.formattedDuration)}</span>` : '';
    const subParts = item.isDownloading ? ['下载未完成'] : [item.year, item.secondaryTitle || item.videoCodec].filter(Boolean);
    const playHover = !item.isDownloading
      ? `<div class="play-hover"><div class="play-circle"><svg viewBox="0 0 24 24"><path d="M8 5v14l11-7z"/></svg></div></div>`
      : '';
    return `
      <div class="card" data-play-id="${item.id}" data-kind="${item.mediaKind}">
        <div class="card-thumb ${item.thumbUrl ? '' : 'img-ready'}">
          ${item.thumbUrl ? `<img src="${item.thumbUrl}" loading="lazy" decoding="async" alt="" onload="this.classList.add('loaded');this.parentElement.classList.add('img-ready')" onerror="this.parentElement.classList.add('img-ready')" />` : ''}
          <div class="card-vignette"></div>
          <div class="card-top"><div style="display:flex;align-items:center;gap:5px;">${badges.join('')}${watchedDot}</div>${moreBtn}</div>
          ${playHover}
          <div class="card-bottom" style="bottom:${item.isInProgress ? '12px' : '9px'}">${ep}${dur}</div>
          ${progress}
        </div>
        <div class="card-title">${esc(item.title)}</div>
        <div class="card-sub" ${item.isDownloading ? 'style="color:rgba(251,191,36,0.85);"' : ''}>${esc(subParts.join(' · ') || item.formattedFileSize)}</div>
      </div>
    `;
  }

  function seriesCardHTML(series) {
    const res = series.resolutionBadge ? `<span class="pill ${series.resolutionBadge === '4K' ? 'accent' : ''}">${esc(series.resolutionBadge)}</span>` : '<span></span>';
    return `
      <div class="card" data-series-id="${esc(series.id)}">
        <div class="card-thumb ${series.thumbUrl ? '' : 'img-ready'}">
          ${series.thumbUrl ? `<img src="${series.thumbUrl}" loading="lazy" decoding="async" alt="" onload="this.classList.add('loaded');this.parentElement.classList.add('img-ready')" onerror="this.parentElement.classList.add('img-ready')" />` : ''}
          <div class="card-vignette"></div>
          <div class="card-top">${res}<span class="dur-pill">${esc(series.episodeCountText)}</span></div>
        </div>
        <div class="card-title">${esc(series.title)}</div>
        <div class="card-sub">${esc([series.year, series.secondaryTitle || '剧集'].filter(Boolean).join(' · '))}</div>
      </div>
    `;
  }

  // Keep only the visible rows (or horizontal cards) plus a small scroll buffer.
  // Existing nodes stay mounted when the window moves by one row.
  let virtualLists = [];
  let renderedView = null;

  function viewKey() {
    return JSON.stringify([state.isPrivate, state.nav, state.sourceId, state.sourceViewMode,
      state.sourceFolderPath, state.selectedSeries, state.selectedSeason, state.search]);
  }

  // Save a visible item and its pixel offset before replacing the DOM. Rebuilding
  // a one-card placeholder temporarily clamps scrollTop to zero.
  function captureScroll(container, key) {
    if (renderedView !== key) return null;
    const anchors = new Map();
    for (const list of virtualLists) {
      const anchor = list.anchor?.();
      if (anchor) anchors.set(list.key, anchor);
    }
    return { top: container.scrollTop, anchors };
  }

  function disposeLists() {
    for (const list of virtualLists) list.dispose?.();
    virtualLists = [];
    renderedFolderMap.clear();
  }

  function cardList(items, render, layout = 'grid', style = '', key = 'files') {
    if (items.length < 80) {
      return `<div class="${layout}" style="${style}">${items.map(render).join('')}</div>`;
    }
    const id = virtualLists.push({ key, items, render, horizontal: layout === 'shelf' }) - 1;
    return `<div class="${layout} windowed" style="${style}" data-window="${id}">${render(items[0])}</div>`;
  }

  function mountLists(container, scroll) {
    let top = scroll?.top ?? 0;
    virtualLists.forEach((list, id) => {
      const host = container.querySelector(`[data-window="${id}"]`);
      const { items, render, horizontal } = list;
      const viewport = horizontal ? host : container;
      let first = 0, end = 1, step = 0, columns = 1, frame = 0;
      function paint() {
        frame = 0;
        if (!step || !host.isConnected) return;
        const rows = Math.ceil(items.length / columns);
        const offset = horizontal ? host.scrollLeft : container.getBoundingClientRect().top - host.getBoundingClientRect().top;
        const size = horizontal ? host.clientWidth : container.clientHeight;
        const startRow = Math.min(rows - 1, Math.max(0, Math.floor(offset / step) - 3));
        const stopRow = Math.min(rows, Math.max(startRow + 1, Math.ceil((offset + size) / step) + 3));
        const start = startRow * columns, stop = Math.min(items.length, stopRow * columns);
        while (first < start && first < end) { host.firstElementChild.remove(); first++; }
        while (end > stop && end > first) { host.lastElementChild.remove(); end--; }
        if (first === end) first = end = start;
        if (start < first) host.insertAdjacentHTML('afterbegin', items.slice(start, first).map(render).join(''));
        if (stop > end) host.insertAdjacentHTML('beforeend', items.slice(end, stop).map(render).join(''));
        first = start;
        end = stop;
        const before = startRow * step, after = (rows - stopRow) * step;
        if (horizontal) {
          host.style.setProperty('--before', before + 'px');
          host.style.setProperty('--after', after + 'px');
        } else {
          host.style.paddingTop = before + 'px';
          host.style.paddingBottom = after + 'px';
        }
      }
      function measure() {
        if (!host.isConnected || !host.clientWidth) return;
        const css = getComputedStyle(host);
        columns = horizontal ? 1 : css.gridTemplateColumns.split(' ').length;
        const card = host.firstElementChild.getBoundingClientRect();
        step = horizontal ? card.width + parseFloat(css.columnGap) : card.height + parseFloat(css.rowGap);
        cancelAnimationFrame(frame);
        paint();
      }
      function schedule() { if (!frame) frame = requestAnimationFrame(paint); }
      const observer = new ResizeObserver(measure);
      observer.observe(container);
      // Vertical padding changes the grid's content box as rows enter and leave.
      // Only the viewport size matters for a vertical grid.
      if (horizontal) observer.observe(host);
      viewport.addEventListener('scroll', schedule, { passive: true });
      window.addEventListener('resize', measure);
      const keyOf = item => item.id ?? item.path;
      const origin = () => horizontal ? 0 :
        host.getBoundingClientRect().top - container.getBoundingClientRect().top + container.scrollTop;
      list.anchor = () => {
        const offset = horizontal ? host.scrollLeft : container.scrollTop - origin();
        if (!step || offset <= 0 || (!horizontal && offset >= host.offsetHeight)) return null;
        const row = Math.floor(offset / step);
        const item = items[row * columns];
        return item && { id: keyOf(item), delta: offset - row * step, offset };
      };
      list.paint = paint;
      list.dispose = () => {
        observer.disconnect();
        cancelAnimationFrame(frame);
        viewport.removeEventListener('scroll', schedule);
        window.removeEventListener('resize', measure);
      };
      measure();
      const anchor = scroll?.anchors.get(list.key);
      if (anchor && step) {
        const i = items.findIndex(item => keyOf(item) === anchor.id);
        const offset = i < 0 ? anchor.offset : Math.floor(i / columns) * step + anchor.delta;
        if (horizontal) host.scrollLeft = offset;
        else top = origin() + offset;
      }
    });
    container.scrollTop = top;
    for (const list of virtualLists) list.paint();
  }

  function renderMain() {
    const container = $('content');
    const lib = state.lib;
    if (!lib) return;
    const key = viewKey();
    const scroll = captureScroll(container, key);
    disposeLists();
    renderedView = key;

    if (state.search.trim()) {
      const q = state.search.trim().toLowerCase();
      const matched = (lib.allItems || []).filter(i =>
        (i.title || '').toLowerCase().includes(q) ||
        (i.secondaryTitle || '').toLowerCase().includes(q) ||
        (i.seriesName || '').toLowerCase().includes(q) ||
        (i.relativePath || '').toLowerCase().includes(q)
      );
      $('pageTitle').textContent = `搜索结果 (${matched.length})`;
      container.innerHTML = matched.length
        ? cardList(matched, mediaCardHTML)
        : `<div class="empty">未找到匹配「${esc(state.search)}」的内容</div>`;
      mountLists(container, scroll);
      return;
    }

    if (state.selectedSeries) {
      const s = (lib.series || []).find(g => g.id === state.selectedSeries);
      if (s) {
        if (s.seasons.length && !s.seasons.includes(state.selectedSeason)) {
          state.selectedSeason = s.seasons[0] || 1;
        }
        $('pageTitle').innerHTML = `<button class="back-btn" id="backSeriesBtn">← 返回</button>`;
        $('backSeriesBtn').onclick = () => {
          state.selectedSeries = null;
          pushRoute(buildCurrentBrowsePath());
          renderMain();
        };
        const eps = s.episodes.filter(e => (e.seasonNumber || 1) === state.selectedSeason);
        const readyEps = s.episodes.filter(e => !e.isDownloading);
        const nextEp = (s.episodes.find(e => e.id === s.nextUpId && !e.isDownloading)) || readyEps[0] || s.episodes.find(e => e.id === s.nextUpId) || s.episodes[0];
        container.innerHTML = `
          <div class="hero" style="height:290px;">
            ${s.thumbUrl ? `<img src="${s.thumbUrl}" alt="" />` : ''}
            <div class="hero-grad"></div>
            <div class="hero-body">
              <div class="badges">
                <span class="pill accent">剧集</span>
                ${s.resolutionBadge ? `<span class="pill">${esc(s.resolutionBadge)}</span>` : ''}
                <span class="pill">${esc(s.episodeCountText)}</span>
              </div>
              <div class="hero-title">${esc(s.title)}</div>
              <div class="hero-sub">${esc(s.secondaryTitle || '')}</div>
              <div class="btn-row">
                ${nextEp ? `<button class="btn-primary" data-play-id="${nextEp.id}">▶ ${nextEp.isInProgress ? '继续播放' : '立即播放'} ${esc(nextEp.episodeCode || '')}</button>` : ''}
                <button class="btn-danger-ghost" id="deleteSeriesBtn" type="button">删除剧集</button>
              </div>
            </div>
          </div>
          ${s.seasons.length > 1 ? `<div class="season-tabs">${s.seasons.map(sn => `<button class="season-tab ${sn === state.selectedSeason ? 'active' : ''}" data-season="${sn}">第 ${sn} 季</button>`).join('')}</div>` : ''}
          <div class="section">
            <div class="section-head"><h2>第 ${state.selectedSeason} 季</h2><span class="section-count">共 ${eps.length} 集</span></div>
            ${cardList(eps, mediaCardHTML, 'grid')}
          </div>
        `;
        const delSeriesBtn = $('deleteSeriesBtn');
        if (delSeriesBtn) {
          delSeriesBtn.onclick = () => openDeleteModal(s.episodes, `删除整部剧集「${s.title}」`, (deletedIds) => {
            const set = new Set(deletedIds);
            if (s.episodes.every(ep => set.has(ep.id))) {
              state.selectedSeries = null;
              pushRoute(buildCurrentBrowsePath());
            }
          });
        }
        container.querySelectorAll('[data-season]').forEach(btn => {
          btn.onclick = () => {
            state.selectedSeason = Number(btn.dataset.season);
            pushRoute(buildCurrentBrowsePath(), true);
            renderMain();
          };
        });
        mountLists(container, scroll);
        return;
      } else {
        // Series was emptied/deleted — return cleanly to browse route so URL doesn't stay stale
        state.selectedSeries = null;
        pushRoute(buildCurrentBrowsePath(), true);
      }
    }

    if (state.nav === 'home') {
      $('pageTitle').textContent = '首页';
      let html = '';
      if (lib.sources?.length) {
        html += `<div class="section"><div class="section-head"><h2>我的媒体</h2><span class="section-count">${lib.sources.length}</span></div><div class="shelf">${lib.sources.map(libraryCategoryCardHTML).join('')}</div></div>`;
      }
      if (lib.continueWatching?.length) {
        html += `<div class="section"><div class="section-head"><h2>继续观看</h2><span class="section-count">${lib.continueWatching.length}</span></div>${cardList(lib.continueWatching, mediaCardHTML, 'shelf', '', 'continueWatching')}</div>`;
      }
      if (lib.series?.length) {
        html += `<div class="section"><div class="section-head"><h2>剧集</h2><span class="section-count">${lib.series.length}</span></div>${cardList(lib.series, seriesCardHTML, 'shelf', '', 'series')}</div>`;
      }
      if (lib.movies?.length) {
        html += `<div class="section"><div class="section-head"><h2>电影</h2><span class="section-count">${lib.movies.length}</span></div>${cardList(lib.movies, mediaCardHTML, 'shelf', '', 'movies')}</div>`;
      }
      if (lib.recentlyAdded?.length) {
        html += `<div class="section"><div class="section-head"><h2>最近添加</h2><span class="section-count">${lib.recentlyAdded.length}</span></div><div class="shelf">${lib.recentlyAdded.map(mediaCardHTML).join('')}</div></div>`;
      }
      if (lib.homeMedia?.length) {
        html += `<div class="section"><div class="section-head"><h2>家庭视频与照片</h2><span class="section-count">${lib.homeMedia.length}</span></div><div class="shelf">${lib.homeMedia.slice(0, 16).map(mediaCardHTML).join('')}</div></div>`;
      }
      if (!html) {
        const hasSources = (lib.sources || []).length > 0;
        const emptyTitle = state.isPrivate
          ? (hasSources ? '隐私空间暂无内容' : '隐私空间暂无媒体库')
          : (hasSources ? '暂无媒体内容' : '还没有添加媒体库');
        const btnLabel = state.isPrivate ? '+ 添加隐私媒体库' : '+ 添加第一个媒体库';
        container.innerHTML = `<div class="empty"><div style="margin-bottom:14px;">${emptyTitle}</div>${!hasSources ? `<button class="btn-primary" id="emptyAddSourceBtn" type="button">${btnLabel}</button>` : ''}</div>`;
        const emptyBtn = $('emptyAddSourceBtn');
        if (emptyBtn) emptyBtn.onclick = openAddSourceModal;
      } else {
        container.innerHTML = html;
      }
      mountLists(container, scroll);
    } else if (state.nav === 'source') {
      const src = (lib.sources || []).find(s => s.id === state.sourceId);
      $('pageTitle').textContent = src ? `${src.name}` : '媒体库';
      const list = lib.bySource.get(state.sourceId) || [];
      const mode = state.sourceViewMode;
      const metaSummary = src ? `${esc(src.contentTypeLabel || '')} · ${esc(src.kind)} · 共 ${list.length} 项` : '';
      const toolbarLeft = (mode === 'folders' && state.sourceFolderPath)
        ? breadcrumbsHTML(src?.name || '根目录', state.sourceFolderPath, 'source')
        : `<span style="color:var(--muted);font-size:12.5px;">${metaSummary}</span>`;
      const toolbar = `
        <div class="sub-toolbar">
          <div class="breadcrumbs">${toolbarLeft}</div>
          <div style="display:flex;align-items:center;gap:8px;">
            <div class="view-seg">
              <button class="view-seg-btn ${mode !== 'folders' ? 'active' : ''}" data-src-mode="flat" type="button">平铺</button>
              <button class="view-seg-btn ${mode === 'folders' ? 'active' : ''}" data-src-mode="folders" type="button">文件夹</button>
            </div>
            <button class="scrape-pill-btn" id="pageScrapeBtn" type="button">✦ 一键刮削</button>
          </div>
        </div>`;
      if (!list.length) {
        container.innerHTML = toolbar + `<div class="empty">该媒体库为空</div>`;
      } else if (mode === 'folders') {
        const listing = buildFolderListing(list, state.sourceFolderPath);
        const foldersHtml = listing.folders.length ? cardList(listing.folders, f => folderCardHTML(f, 'source'), 'grid',
          listing.files.length ? 'margin-bottom:24px' : '', 'folders') : '';
        const filesHtml = listing.files.length ? cardList(listing.files, mediaCardHTML) : '';
        container.innerHTML = toolbar + (foldersHtml + filesHtml || `<div class="empty">该目录为空</div>`);
      } else {
        container.innerHTML = toolbar + cardList(list, mediaCardHTML);
      }
      mountLists(container, scroll);
      container.querySelectorAll('[data-src-mode]').forEach(b => {
        b.onclick = () => {
          state.sourceViewMode = b.dataset.srcMode;
          localStorage.setItem('lumina.web.viewMode', state.sourceViewMode);
          renderMain();
        };
      });
      const psBtn = $('pageScrapeBtn');
      if (psBtn && src) psBtn.onclick = () => triggerScrape(src.id, false);
    }
  }

  function requestPlayItem(item, fromZero = false) {
    if (!item) return;
    if (item.mediaKind === 'photo') {
      openPhotoLightbox(item);
      return;
    }
    if (item.isTempDownload) {
      showToast('该文件为下载临时文件，请等待下载完成后刷新', true);
      return;
    }
    if (item.isDownloading && !confirm('该视频尚未下载完成，仍要播放吗？')) {
      return;
    }
    openPlayer(item, fromZero);
  }

  let cardMenuItem = null;
  function closeCardMenu() {
    $('cardMenu')?.classList.remove('open');
    cardMenuItem = null;
  }

  function openCardMenu(item, anchorEl) {
    closeFolderMenu();
    closeSourceMenu();
    closeConsolePopover();
    cardMenuItem = item;
    const menu = $('cardMenu');
    if (!menu) return;
    const isPhoto = item.mediaKind === 'photo';
    $('cmPlayStartBtn').style.display = (isPhoto || item.isTempDownload) ? 'none' : '';
    $('cmResetProgressBtn').style.display = (!isPhoto && item.isInProgress) ? '' : 'none';
    $('cmToggleWatchedBtn').style.display = isPhoto ? 'none' : '';
    $('cmToggleWatchedBtn').textContent = item.isWatched ? '标为未看' : '标为已看';
    $('cmCastBtn').style.display = canCast(item) ? '' : 'none';
    $('cmDetailsBtn').style.display = isPhoto ? 'none' : '';
    menu.classList.add('open');
    const r = anchorEl.getBoundingClientRect();
    const mw = menu.offsetWidth || 156;
    const mh = menu.offsetHeight || 126;
    const left = Math.max(8, Math.min(window.innerWidth - mw - 8, r.right - mw));
    const top = (r.bottom + mh + 8 > window.innerHeight) ? Math.max(8, r.top - mh - 6) : (r.bottom + 6);
    menu.style.left = `${left}px`;
    menu.style.top = `${top}px`;
  }

  function postPlayback(item, action, fields = {}, keepalive = false) {
    const prefix = state.isPrivate ? '/api/private' : '/api';
    return fetch(`${prefix}/items/${item.id}/${action}`, {
      method: 'POST', keepalive,
      headers: apiHeaders({ 'Content-Type': 'application/json' }),
      body: JSON.stringify({ fingerprint: item.fingerprint, ...fields })
    });
  }

  async function changeWatched(item, action) {
    if (!item) return;
    const epoch = spaceEpoch;
    try {
      const res = await postPlayback(item, action);
      const data = await res.json().catch(() => ({}));
      if (epoch !== spaceEpoch) return;
      if (!res.ok) showToast(data.error || '操作失败，请重试', true);
      else showToast(action === 'reset-progress' ? '已移出继续观看' : (data.isWatched ? '已标记为已观看' : '已标记为未观看'));
      await loadAll(false);
    } catch {
      if (epoch === spaceEpoch) showToast('操作失败，请重试', true);
    }
  }
  const resetProgressItem = item => changeWatched(item, 'reset-progress');
  const toggleWatchedItem = item => changeWatched(item, 'watched');

  // The browser sends only an advertised device ID and an indexed media ID.
  // The Mac resolves both endpoints and enforces the sharing policy.
  let castItem = null, castDevice = '', castTimer = null, castTickTimer = null, castRequest = 0;
  let castDragging = false, castPaused = false, castDuration = 0, castPosition = 0, castSettleUntil = 0;
  function canCast(item) {
    return state.info?.castEnabled && !state.isPrivate && item && item.mediaKind !== 'photo'
      && !item.isDownloading && !item.isTempDownload;
  }

  function updateWebCastPill(title, deviceName) {
    const pill = $('webCastPill');
    if (!pill) return;
    if (!state.isPrivate && state.info?.castEnabled && (title || deviceName)) {
      pill.style.display = '';
      $('webCastPillLabel').textContent = '投屏中 · ' + (deviceName || title);
    } else {
      pill.style.display = 'none';
    }
  }

  function stopCastTicker() {
    if (castTickTimer) { clearInterval(castTickTimer); castTickTimer = null; }
  }

  function startCastTicker() {
    stopCastTicker();
    castTickTimer = setInterval(() => {
      if (!$('castDialog').open || !castDevice || castPaused || castDragging || castDuration <= 1) return;
      if (castPosition < castDuration) {
        castPosition = Math.min(castDuration, castPosition + 1);
        $('castSeek').value = Math.floor(castPosition);
        $('castTimeCur').textContent = fmtTime(Math.floor(castPosition));
      }
    }, 1000);
  }

  function clearCastState() {
    castRequest++;
    clearTimeout(castTimer);
    stopCastTicker();
    castItem = null;
    castDevice = '';
    castDragging = false;
    castPaused = false;
    castDuration = 0;
    castPosition = 0;
    castSettleUntil = 0;
    $('castDialog').querySelectorAll('button, select').forEach(b => { b.disabled = false; });
    for (const id of ['castTitle', 'castDevices', 'castMessage', 'castPlaying']) $(id).replaceChildren();
    $('castPickSection').hidden = false;
    $('castControls').hidden = true;
    $('castSeekRow').hidden = true;
    if ($('castSubtitle')) {
      $('castSubtitle').hidden = true;
      $('castSubtitle').innerHTML = '<option value="-1">字幕：关闭</option>';
    }
    if ($('castActiveSubRow')) $('castActiveSubRow').hidden = true;
  }
  function closeCastDialog() {
    if ($('castDialog').open) $('castDialog').close();
    clearCastState();
  }
  $('castDialog').oncancel = event => { event.preventDefault(); closeCastDialog(); };
  $('castDialog').onclose = () => { if (!$('castDialog').open) clearCastState(); };
  $('castClose').onclick = closeCastDialog;

  function populateSubtitleSelect(el, list, selectedIdx, prefix = '字幕') {
    if (!el) return;
    el.innerHTML = `<option value="-1">${prefix}：关闭</option>` +
      (list || []).map(s => `<option value="${s.index}">${esc(s.label)}</option>`).join('');
    const valid = (list || []).some(s => s.index === selectedIdx);
    el.value = valid ? String(selectedIdx) : '-1';
  }

  function showCastDevices(data) {
    castDevice = data.active || '';
    castPaused = !!data.paused;
    updateWebCastPill(castDevice ? data.title : '', castDevice ? data.activeDeviceName : '');
    if (castItem) {
      const shared = data.sources?.includes(castItem.sourceId);
      const devices = data.devices || [];
      $('castDevices').replaceChildren();
      if (!shared) $('castMessage').textContent = '请先在 Mac「偏好设置 → 投屏」中勾选这个媒体库。';
      else if (!devices.length) $('castMessage').textContent = '未找到设备，请确认电视或投影仪已开启投屏接收，并与 Mac 处于同一局域网。';
      else {
        $('castMessage').textContent = '';
        for (const device of devices) {
          const button = document.createElement('button');
          button.className = 'btn-secondary' + (device.id === castDevice ? ' active' : '');
          button.type = 'button';
          button.textContent = device.name;
          const meta = document.createElement('span');
          meta.className = 'cast-dev-meta';
          if (device.id === castDevice) {
            const tag = document.createElement('span');
            tag.className = 'cast-active-tag';
            tag.textContent = '投放中';
            meta.append(tag);
          }
          const address = document.createElement('small');
          address.textContent = device.address;
          meta.append(address);
          button.append(meta);
          button.onclick = () => castAction('cast', device.id);
          $('castDevices').append(button);
        }
      }
    } else if (!castDevice) {
      $('castMessage').textContent = '当前没有正在投屏的内容。';
    } else {
      $('castMessage').textContent = '';
    }
    $('castControls').hidden = !castDevice;
    const playback = data.paused ? '已暂停' : '播放中';
    const devLabel = data.activeDeviceName ? data.activeDeviceName + ' · ' : '';
    $('castPlaying').textContent = data.title
      ? data.title + ' · ' + devLabel + (data.compatible ? '兼容' : '原画') + ' · ' + playback
      : '';
    const toggleBtn = $('castPlayPauseBtn');
    if (toggleBtn) {
      toggleBtn.dataset.transport = data.paused ? 'play' : 'pause';
      toggleBtn.textContent = data.paused ? '继续播放' : '暂停';
    }
    const maxSec = Math.floor(data.duration || 0);
    castDuration = maxSec;
    const showSeek = !!castDevice && maxSec > 1;
    $('castSeekRow').hidden = !showSeek;
    if (showSeek) {
      const seekInput = $('castSeek');
      seekInput.max = maxSec;
      $('castTimeDur').textContent = fmtTime(maxSec);
      const serverPos = Math.min(Math.max(0, Math.floor(data.position || 0)), maxSec);
      const inSettle = Date.now() < castSettleUntil;
      if (!castDragging) {
        if (!inSettle || Math.abs(serverPos - castPosition) <= 4) {
          if (inSettle) castSettleUntil = 0;
          castPosition = serverPos;
          seekInput.value = serverPos;
          $('castTimeCur').textContent = fmtTime(serverPos);
        }
      }
      startCastTicker();
    } else {
      stopCastTicker();
    }

    const activeSubRow = $('castActiveSubRow');
    const activeSubSel = $('castActiveSubtitle');
    if (activeSubRow && activeSubSel) {
      const activeSubs = Array.isArray(data.subtitles) ? data.subtitles : [];
      if (castDevice && activeSubs.length > 0) {
        activeSubRow.hidden = false;
        populateSubtitleSelect(activeSubSel, activeSubs, typeof data.subtitle === 'number' ? data.subtitle : -1, '投屏字幕');
      } else {
        activeSubRow.hidden = true;
      }
    }
  }

  async function castAction(action, device = castDevice) {
    const allowed = castItem ? canCast(castItem) : (state.info?.castEnabled && !state.isPrivate);
    if (!allowed || !$('castDialog').open) return;
    const seq = ++castRequest;
    clearTimeout(castTimer);
    const item = castItem;
    const player = !!(item && state.playingItem === item);
    const seconds = action === 'seek' ? Number($('castSeek').value)
      : player ? effectiveCurrentTime() : (item?.isInProgress ? item.playbackPosition : 0);
    const silent = action === 'list';
    const buttons = $('castDialog').querySelectorAll('button:not(#castClose), select');
    if (action === 'seek') {
      castPosition = seconds;
      castSettleUntil = Date.now() + 4500;
      $('castSeek').value = Math.floor(seconds);
      $('castTimeCur').textContent = fmtTime(Math.floor(seconds));
    }
    if (!silent) {
      buttons.forEach(b => { b.disabled = true; });
      $('castMessage').textContent = action === 'refresh' ? '正在搜索…' : (action === 'seek' ? '正在跳转…' : '正在连接…');
    }
    try {
      const bodyPayload = { action, device, seconds: seconds || 0, mode: $('castMode').value };
      if (action === 'cast' && $('castSubtitle') && !$('castSubtitle').hidden) {
        const subVal = Number($('castSubtitle').value);
        if (Number.isFinite(subVal) && subVal >= 0) bodyPayload.subtitle = subVal;
      } else if (action === 'subtitle' && $('castActiveSubtitle')) {
        bodyPayload.subtitle = Number($('castActiveSubtitle').value);
      }
      if (item) {
        bodyPayload.item = item.id;
        bodyPayload.fingerprint = item.fingerprint;
      }
      const res = await fetch('/api/cast', action === 'list' ? { cache: 'no-store' } : {
        method: 'POST', headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(bodyPayload)
      });
      const data = await res.json().catch(() => ({}));
      if (seq !== castRequest || state.isPrivate) return;
      if (!res.ok) throw new Error(data.error || '投屏失败');
      if (action === 'cast' && player && state.playingItem === item) videoEl.pause();
      showCastDevices(data);
      if (action === 'refresh' || castDevice) {
        castTimer = setTimeout(() => castAction('list'), 2000);
      }
    } catch (error) {
      if (seq === castRequest) $('castMessage').textContent = error.message || '无法连接投屏服务';
    } finally {
      if (!silent && seq === castRequest) buttons.forEach(b => { b.disabled = false; });
    }
  }

  async function openCastDialog(item = null) {
    if (item ? !canCast(item) : !(state.info?.castEnabled && !state.isPrivate)) return;
    const epoch = spaceEpoch;
    try {
      if (document.fullscreenElement || document.webkitFullscreenElement) {
        await (document.exitFullscreen || document.webkitExitFullscreen)?.call(document);
      } else if (videoEl.webkitDisplayingFullscreen) {
        videoEl.webkitExitFullscreen?.();
      }
      // Legacy WebKit exits asynchronously without returning a promise.
      for (let i = 0; i < 20 && (document.fullscreenElement || document.webkitFullscreenElement ||
          videoEl.webkitDisplayingFullscreen); i++) {
        await new Promise(resolve => setTimeout(resolve, 50));
      }
      if (document.fullscreenElement || document.webkitFullscreenElement || videoEl.webkitDisplayingFullscreen) {
        throw new Error();
      }
    } catch {
      if (epoch === spaceEpoch) showToast('请先退出全屏再投屏', true);
      return;
    }
    const stillAllowed = item ? canCast(item) : (state.info?.castEnabled && !state.isPrivate);
    if (epoch !== spaceEpoch || !stillAllowed || $('castDialog').open) return;
    clearCastState();
    castItem = item;
    $('castPickSection').hidden = !item;
    $('castTitle').textContent = item ? item.title : '';
    $('castMode').value = 'auto';
    $('castSeek').value = 0;
    $('castTimeCur').textContent = '0:00';
    $('castTimeDur').textContent = '0:00';
    $('castDialog').showModal();
    if (item && $('castSubtitle')) {
      fetch(`/api/subtitles/${item.id}`, { headers: apiHeaders() }).then(r => r.json()).then(d => {
        if (castItem !== item || !$('castDialog').open) return;
        const list = (Array.isArray(d.subtitles) ? d.subtitles : []).filter(s => s.dlnaSupported !== false);
        if (list.length > 0) {
          const preferred = list.find(s => s.language === 'zh') || list[0];
          populateSubtitleSelect($('castSubtitle'), list, preferred.index, '字幕');
          $('castSubtitle').hidden = false;
        }
      }).catch(() => {});
    }
    castAction(item ? 'refresh' : 'list');
  }
  $('castRefresh').onclick = () => castAction('refresh');
  if ($('castActiveSubtitle')) {
    $('castActiveSubtitle').onchange = () => castAction('subtitle');
  }
  $('castSeek').onpointerdown = () => { castDragging = true; };
  $('castSeek').onpointercancel = () => { castDragging = false; };
  $('castSeek').onblur = () => { castDragging = false; };
  $('castSeek').oninput = () => {
    castDragging = true;
    const v = Number($('castSeek').value);
    castPosition = v;
    $('castTimeCur').textContent = fmtTime(v);
  };
  $('castSeek').onchange = () => {
    castDragging = false;
    const v = Number($('castSeek').value);
    castPosition = v;
    castSettleUntil = Date.now() + 4500;
    $('castTimeCur').textContent = fmtTime(v);
    castAction('seek');
  };
  $('castControls').querySelectorAll('[data-transport]').forEach(button => {
    button.onclick = () => castAction(button.dataset.transport);
  });
  $('cmCastBtn').onclick = () => { const item = cardMenuItem; closeCardMenu(); openCastDialog(item); };
  $('playerCastBtn').onclick = () => openCastDialog(state.playingItem);
  $('webCastPill').onclick = () => openCastDialog(null);

  let infoModalItem = null;
  function openInfoModal(item) {
    infoModalItem = item;
    $('infoTitle').textContent = item.title;
    $('infoSub').textContent = [item.year, item.secondaryTitle, item.episodeCode].filter(Boolean).join(' · ') || item.sourceName;
    const rows = [
      ['分辨率', (item.width && item.height) ? `${item.width} × ${item.height}` : (item.resolutionBadge || '-')],
      ['视频编码', [item.videoCodec, item.hdrType].filter(Boolean).join(' · ') || '-'],
      ['音频编码', item.audioCodec || '-'],
      ['时长', item.formattedDuration || '-'],
      ['文件大小', item.formattedFileSize || '-'],
      ['来源媒体库', [item.sourceName, item.sourceKind].filter(Boolean).join(' · ') || '-'],
      ['播放方式', itemSupportsDirectPlay(item) ? '原画直连' : (itemSupportsRemux(item) ? '无损封装直出' : 'Mac 硬件转码')],
      ['观看状态', item.isWatched ? '已观看' : (item.isInProgress ? `已看 ${Math.round(item.progress * 100)}%` : '未观看')]
    ];
    $('infoGrid').innerHTML = rows.map(([k, v]) => `<div><div class="info-kv-k">${esc(k)}</div><div class="info-kv-v">${esc(v)}</div></div>`).join('');
    const playBtn = $('infoPlayBtn');
    if (playBtn) {
      playBtn.disabled = !!item.isTempDownload;
      playBtn.textContent = item.isTempDownload ? '文件下载中' : (item.isInProgress ? '继续播放' : '立即播放');
    }
    const resetBtn = $('infoResetProgressBtn');
    if (resetBtn) resetBtn.style.display = item.isInProgress ? '' : 'none';
    $('infoToggleWatchedBtn').textContent = item.isWatched ? '标为未看' : '标为已看';
    $('infoModal').classList.add('open');
  }
  function closeInfoModal() {
    $('infoModal')?.classList.remove('open');
    infoModalItem = null;
  }

  $('cmPlayStartBtn').onclick = () => { const it = cardMenuItem; closeCardMenu(); if (it) requestPlayItem(it, true); };
  $('cmResetProgressBtn').onclick = () => { const it = cardMenuItem; closeCardMenu(); if (it) resetProgressItem(it); };
  $('cmToggleWatchedBtn').onclick = () => { const it = cardMenuItem; closeCardMenu(); if (it) toggleWatchedItem(it); };
  $('cmDetailsBtn').onclick = () => { const it = cardMenuItem; closeCardMenu(); if (it) openInfoModal(it); };
  $('cmDeleteBtn').onclick = () => { const it = cardMenuItem; closeCardMenu(); if (it) openDeleteModal([it]); };
  $('infoCloseBtn').onclick = closeInfoModal;
  $('infoModal').onclick = (e) => { if (e.target === $('infoModal')) closeInfoModal(); };
  $('infoPlayBtn').onclick = () => { const it = infoModalItem; closeInfoModal(); if (it) requestPlayItem(it, false); };
  $('infoResetProgressBtn').onclick = async () => { const it = infoModalItem; closeInfoModal(); if (it) await resetProgressItem(it); };
  $('infoToggleWatchedBtn').onclick = async () => { const it = infoModalItem; closeInfoModal(); if (it) await toggleWatchedItem(it); };
  $('infoDeleteBtn').onclick = () => { const it = infoModalItem; closeInfoModal(); if (it) openDeleteModal([it]); };

  // --- Jellyfin-Style Permanent Media Deletion Modal ---
  let deleteModalItems = [];
  let deleteModalOnDone = null;
  let deleteInFlight = false;
  let deleteRequestSeq = 0;

  function formatBytesHuman(bytes) {
    if (!bytes || bytes <= 0) return '0 B';
    const units = ['B', 'KB', 'MB', 'GB', 'TB'];
    let v = bytes, idx = 0;
    while (v >= 1024 && idx < units.length - 1) { v /= 1024; idx++; }
    return `${v >= 100 || idx === 0 ? Math.round(v) : v.toFixed(1)} ${units[idx]}`;
  }

  function openDeleteModal(items, customTitle = null, onDone = null) {
    if (!items || !items.length) return;
    deleteRequestSeq += 1;
    deleteModalItems = items;
    deleteModalOnDone = onDone;
    deleteInFlight = false;

    const hasLocal = items.some(i => i.sourceKind === '本地');
    const hasRemote = items.some(i => i.sourceKind && i.sourceKind !== '本地');
    const title = customTitle || (items.length === 1 ? `删除「${items[0].title}」` : `删除 ${items.length} 个媒体文件`);
    $('delTitle').textContent = title;
    if (hasLocal && !hasRemote) {
      $('delConsequence').textContent = '以下本地文件将移至 Mac 系统「废纸篓」，并同步从 Lumina 媒体库中移除。';
    } else if (hasRemote && !hasLocal) {
      $('delConsequence').textContent = '以下文件将从 NAS 永久删除且无法恢复，同时从 Lumina 媒体库中移除。';
    } else {
      $('delConsequence').textContent = '本地文件将移至系统「废纸篓」，NAS 远程文件将被永久删除且无法恢复，同时从媒体库中移除。';
    }

    const totalBytes = items.reduce((acc, i) => acc + (Number(i.fileSize) || 0), 0);
    $('delSummary').textContent = `共 ${items.length} 项 · ${formatBytesHuman(totalBytes)}`;
    $('delFileList').innerHTML = items.map(i => `
      <div class="del-row">
        <span class="del-badge">${esc(i.sourceKind || '文件')}</span>
        <span class="del-path" title="${esc((i.sourceName ? i.sourceName + ' / ' : '') + (i.relativePath || i.title))}">${esc((i.sourceName ? i.sourceName + ' / ' : '') + (i.relativePath || i.title))}</span>
        <span class="del-size">${esc(i.formattedFileSize || '')}</span>
      </div>
    `).join('');

    const errBox = $('delErrorBox');
    errBox.style.display = 'none';
    errBox.innerHTML = '';

    const confirmBtn = $('delConfirmBtn');
    confirmBtn.disabled = false;
    confirmBtn.style.display = '';
    const actionWord = (hasLocal && !hasRemote) ? '移至废纸篓' : '永久删除';
    confirmBtn.textContent = items.length > 1 ? `${actionWord} (${items.length})` : actionWord;
    $('delCancelBtn').textContent = '取消';
    $('delCancelBtn').disabled = false;
    $('delCloseBtn').disabled = false;
    $('deleteMediaModal').classList.add('open');
  }

  function closeDeleteModal(force = false) {
    if (deleteInFlight && !force) return;
    deleteRequestSeq += 1;
    $('deleteMediaModal')?.classList.remove('open');
    deleteModalItems = [];
    deleteModalOnDone = null;
    if (force) {
      deleteInFlight = false;
      $('delCloseBtn').disabled = false;
      $('delCancelBtn').disabled = false;
    }
  }

  async function confirmDeleteMedia() {
    if (deleteInFlight || !deleteModalItems.length) return;
    const reqSeq = deleteRequestSeq;
    deleteInFlight = true;
    const confirmBtn = $('delConfirmBtn');
    const cancelBtn = $('delCancelBtn');
    const closeBtn = $('delCloseBtn');
    confirmBtn.disabled = true;
    cancelBtn.disabled = true;
    closeBtn.disabled = true;
    confirmBtn.textContent = '正在删除...';
    const errBox = $('delErrorBox');
    errBox.style.display = 'none';

    const endpoint = state.isPrivate ? '/api/private/items/delete' : '/api/items/delete';
    try {
      const res = await fetch(endpoint, {
        method: 'POST',
        headers: { ...apiHeaders(), 'Content-Type': 'application/json' },
        body: JSON.stringify({ itemIds: deleteModalItems.map(i => i.id) })
      });
      if (reqSeq !== deleteRequestSeq) return;
      const data = await res.json().catch(() => ({}));
      if (!res.ok) {
        throw new Error(data.error || `删除失败（HTTP ${res.status}）`);
      }
      const deletedIds = data.deletedIds || [];
      const failed = data.failed || [];
      if (deletedIds.length) {
        if (typeof deleteModalOnDone === 'function') deleteModalOnDone(deletedIds);
        await loadAll(false);
        if (reqSeq !== deleteRequestSeq) return;
      }
      if (!failed.length) {
        deleteInFlight = false;
        closeBtn.disabled = false;
        closeDeleteModal();
        showToast(deletedIds.length === 1 ? '已删除文件并清理缓存' : `已删除 ${deletedIds.length} 个文件并清理缓存`);
      } else {
        deleteInFlight = false;
        closeBtn.disabled = false;
        const head = deletedIds.length
          ? `已删除 ${deletedIds.length} 项，以下 ${failed.length} 项删除失败：`
          : `删除失败（共 ${failed.length} 项）：`;
        errBox.innerHTML = `<div style="font-weight:600;margin-bottom:4px;">${esc(head)}</div>` +
          failed.map(f => `<div>• ${esc(f.title || '')}：${esc(f.error || '未知错误')}</div>`).join('');
        errBox.style.display = 'block';
        confirmBtn.style.display = 'none';
        cancelBtn.disabled = false;
        cancelBtn.textContent = '关闭';
      }
    } catch (err) {
      if (reqSeq !== deleteRequestSeq) return;
      deleteInFlight = false;
      closeBtn.disabled = false;
      errBox.textContent = err?.message || '删除请求失败，请检查网络连接';
      errBox.style.display = 'block';
      confirmBtn.disabled = false;
      confirmBtn.textContent = '重试删除';
      cancelBtn.disabled = false;
    }
  }

  function closeFolderMenu() {
    $('folderMenu')?.classList.remove('open');
    folderMenuTarget = null;
  }

  function openFolderMenu(entry, anchorEl) {
    closeCardMenu();
    closeSourceMenu();
    closeConsolePopover();
    folderMenuTarget = entry;
    const menu = $('folderMenu');
    if (!menu) return;
    $('fmDeleteBtn').textContent = `删除文件夹内媒体 (${entry.folder.itemCount})...`;
    menu.classList.add('open');
    const r = anchorEl.getBoundingClientRect();
    const mw = menu.offsetWidth || 176;
    const mh = menu.offsetHeight || 84;
    const left = Math.max(8, Math.min(window.innerWidth - mw - 8, r.right - mw));
    const top = (r.bottom + mh + 8 > window.innerHeight) ? Math.max(8, r.top - mh - 6) : (r.bottom + 6);
    menu.style.left = `${left}px`;
    menu.style.top = `${top}px`;
  }

  $('fmOpenBtn').onclick = () => {
    const t = folderMenuTarget;
    closeFolderMenu();
    if (!t) return;
    state.sourceFolderPath = t.folder.path;
    renderMain();
  };
  $('fmDeleteBtn').onclick = () => {
    const t = folderMenuTarget;
    closeFolderMenu();
    if (!t || !t.folder.items?.length) return;
    openDeleteModal(t.folder.items, `删除「${t.folder.name}」中的全部媒体`);
  };

  $('delCloseBtn').onclick = () => closeDeleteModal();
  $('delCancelBtn').onclick = () => closeDeleteModal();
  $('delConfirmBtn').onclick = confirmDeleteMedia;
  $('deleteMediaModal').onclick = (e) => { if (e.target === $('deleteMediaModal')) closeDeleteModal(); };
  document.addEventListener('click', (e) => {
    if (!e.target.closest?.('#cardMenu') && !e.target.closest?.('[data-more-id]')) {
      closeCardMenu();
    }
    if (!e.target.closest?.('#folderMenu') && !e.target.closest?.('[data-folder-more]')) {
      closeFolderMenu();
    }
    if (!e.target.closest?.('#sourceMenu') && !e.target.closest?.('[data-src-more]')) {
      closeSourceMenu();
    }
    if (!e.target.closest?.('.proto-more-wrap')) {
      $('asMoreProtoMenu')?.classList.remove('open');
    }
    if (!e.target.closest?.('#consolePopover') && !e.target.closest?.('#consoleBtn')) {
      closeConsolePopover();
    }
  });

  // --- Lightweight Web Console (On-Demand Memory Telemetry & Task Queue) ---
  let consolePollTimer = null;
  let consoleRetryTimer = null;
  let consoleOpen = false;

  function closeConsolePopover() {
    clearTimeout(consoleRetryTimer);
    consoleRetryTimer = null;
    if (!consoleOpen) return;
    consoleOpen = false;
    $('consolePopover')?.classList.remove('open');
    clearInterval(consolePollTimer);
    consolePollTimer = null;
  }

  async function refreshConsole(trackUntilIdle = false, retryIfIdle = false) {
    const epoch = spaceEpoch;
    const endpoint = state.isPrivate ? '/api/private/console' : '/api/console';
    try {
      const res = await fetch(endpoint, { headers: apiHeaders() });
      if (!res.ok) return;
      const data = await res.json().catch(() => ({}));
      if (epoch !== spaceEpoch) return;
      renderConsole(data);
      if (trackUntilIdle && data.hasActiveTasks && !consolePollTimer) {
        clearTimeout(consoleRetryTimer);
        consoleRetryTimer = null;
        consolePollTimer = setInterval(async () => {
          if (epoch !== spaceEpoch) return;
          const r = await fetch(endpoint, { headers: apiHeaders() }).catch(() => null);
          if (!r || !r.ok) return;
          const d = await r.json();
          if (epoch !== spaceEpoch) return;
          renderConsole(d);
          if (!d.hasActiveTasks && !consoleOpen) {
            clearInterval(consolePollTimer);
            consolePollTimer = null;
            loadAll(false);
          }
        }, 1500);
      } else if (trackUntilIdle && retryIfIdle && !data.hasActiveTasks) {
        clearTimeout(consoleRetryTimer);
        consoleRetryTimer = setTimeout(() => {
          consoleRetryTimer = null;
          if (epoch === spaceEpoch) refreshConsole(true, false);
        }, 900);
      }
    } catch {}
  }

  function renderConsole(data) {
    if (!data) return;
    const epoch = spaceEpoch;
    const tasks = data.tasks || [];
    const active = tasks.find(t => t.isActive);
    const btn = $('consoleBtn');
    const lbl = $('consoleBtnLabel');
    if (btn && lbl) {
      if (active) {
        btn.classList.add('busy');
        lbl.textContent = active.totalUnits > 0
          ? `${active.shortLabel} ${active.completedUnits}/${active.totalUnits}`
          : `${active.shortLabel}中`;
      } else {
        btn.classList.remove('busy');
        lbl.textContent = '';
      }
    }

    if (!consoleOpen) return;
    $('consoleTitle').textContent = state.isPrivate ? '控制台 · 隐私空间' : '控制台';
    $('consoleMemVal').textContent = data.memory?.appFormatted || '—';
    const pct = Math.min(100, Math.max(4, ((data.memory?.appBytes || 0) / (1024 * 1024 * 1024)) * 100));
    $('consoleMemBar').style.width = `${pct.toFixed(1)}%`;
    const netEl = $('consoleNetwork');
    netEl.textContent = data.runtime?.networkFormatted || '空闲';
    netEl.classList.toggle('hl', (data.runtime?.networkBytesPerSec || 0) >= 1024);
    const tcEl = $('consoleTranscodes');
    tcEl.textContent = data.runtime?.transcodeLabel || '空闲';
    tcEl.classList.toggle('hl', (data.runtime?.activeTranscodes || 0) > 0);
    const wsEl = $('consoleWebSvc');
    wsEl.textContent = data.runtime?.webServiceLabel || '—';
    wsEl.classList.toggle('hl', !!data.runtime?.webServerRunning);
    $('consolePower').textContent = data.runtime?.powerLabel || '—';

    const actionBtn = $('consoleTaskActionBtn');
    if (data.hasActiveTasks) {
      actionBtn.style.display = 'inline';
      actionBtn.textContent = '取消';
      actionBtn.classList.remove('muted');
      actionBtn.onclick = async () => {
        const ep = state.isPrivate ? '/api/private/tasks/cancel' : '/api/tasks/cancel';
        await fetch(ep, { method: 'POST', headers: apiHeaders() }).catch(() => {});
        if (epoch === spaceEpoch) refreshConsole(false);
      };
    } else if (tasks.length) {
      actionBtn.style.display = 'inline';
      actionBtn.textContent = '清空';
      actionBtn.classList.add('muted');
      actionBtn.onclick = async () => {
        const ep = state.isPrivate ? '/api/private/tasks/clear' : '/api/tasks/clear';
        await fetch(ep, { method: 'POST', headers: apiHeaders() }).catch(() => {});
        if (epoch === spaceEpoch) refreshConsole(false);
      };
    } else {
      actionBtn.style.display = 'none';
    }

    const listEl = $('consoleTaskList');
    if (!tasks.length) {
      listEl.innerHTML = '<div class="console-empty">当前无运行任务</div>';
    } else {
      listEl.innerHTML = tasks.map(t => {
        const bar = (t.isActive && typeof t.progress === 'number')
          ? `<div class="console-bar"><div class="console-bar-fill" style="width:${Math.round(t.progress * 100)}%"></div></div>`
          : '';
        return `
          <div class="console-task ${t.isActive ? 'active' : ''}">
            <div class="console-task-top">
              <span class="console-task-title">${esc(t.title)}</span>
              <span class="console-task-stat">${esc(t.statusLabel)}</span>
            </div>
            ${bar}
            ${t.detail ? `<div class="console-task-detail">${esc(t.detail)}</div>` : ''}
          </div>
        `;
      }).join('');
    }
  }

  $('consoleBtn').onclick = (e) => {
    e.stopPropagation();
    closeCardMenu();
    closeFolderMenu();
    closeSourceMenu();
    if (consoleOpen) {
      closeConsolePopover();
    } else {
      consoleOpen = true;
      $('consolePopover').classList.add('open');
      refreshConsole(false);
      clearInterval(consolePollTimer);
      consolePollTimer = setInterval(() => refreshConsole(false), 1500);
    }
  };
  $('consoleCloseBtn').onclick = closeConsolePopover;
  $('consoleTrimBtn').onclick = async () => {
    const epoch = spaceEpoch;
    const ep = state.isPrivate ? '/api/private/console/trim-memory' : '/api/console/trim-memory';
    try {
      const res = await fetch(ep, { method: 'POST', headers: apiHeaders() });
      if (epoch !== spaceEpoch) return;
      if (!res.ok) throw new Error();
      showToast('已释放缓存');
      refreshConsole(false);
    } catch {
      if (epoch !== spaceEpoch) return;
      showToast('释放失败', true);
    }
  };

  // --- Web Library Management (Add / Rescan / Delete Sources in Normal & Private Space) ---
  let sourceMenuTarget = null;
  function closeSourceMenu() {
    $('sourceMenu')?.classList.remove('open');
    sourceMenuTarget = null;
  }
  function openSourceMenu(src, anchorEl) {
    closeCardMenu();
    closeFolderMenu();
    closeConsolePopover();
    sourceMenuTarget = src;
    const menu = $('sourceMenu');
    if (!menu) return;
    menu.classList.add('open');
    const r = anchorEl.getBoundingClientRect();
    const mw = menu.offsetWidth || 156;
    const mh = menu.offsetHeight || 176;
    const left = Math.max(8, Math.min(window.innerWidth - mw - 8, r.right - mw));
    const top = (r.bottom + mh + 8 > window.innerHeight) ? Math.max(8, r.top - mh - 6) : (r.bottom + 4);
    menu.style.left = `${left}px`;
    menu.style.top = `${top}px`;
  }

  $('smEditBtn').onclick = () => {
    const src = sourceMenuTarget;
    closeSourceMenu();
    if (src) openEditSourceModal(src);
  };

  $('smRenameBtn').onclick = async () => {
    const epoch = spaceEpoch;
    const src = sourceMenuTarget;
    closeSourceMenu();
    if (!src) return;
    const nextName = prompt('输入新的媒体库名称：', src.name);
    if (nextName === null) return;
    const trimmed = nextName.trim();
    if (!trimmed || trimmed === src.name) return;
    const prefix = state.isPrivate ? '/api/private' : '/api';
    try {
      const res = await fetch(`${prefix}/sources/${src.id}/rename`, {
        method: 'POST',
        headers: apiHeaders({ 'Content-Type': 'application/json' }),
        body: JSON.stringify({ name: trimmed })
      });
      if (epoch !== spaceEpoch) return;
      if (!res.ok) throw new Error();
      showToast(`已重命名为「${trimmed}」`);
      await loadAll(false);
    } catch {
      if (epoch !== spaceEpoch) return;
      showToast('重命名失败，请重试', true);
    }
  };

  $('smScrapeBtn').onclick = () => {
    const src = sourceMenuTarget;
    closeSourceMenu();
    if (src) triggerScrape(src.id, false);
  };

  $('smRescanBtn').onclick = async () => {
    const epoch = spaceEpoch;
    const src = sourceMenuTarget;
    closeSourceMenu();
    if (!src) return;
    const prefix = state.isPrivate ? '/api/private' : '/api';
    try {
      const res = await fetch(`${prefix}/sources/${src.id}/scan`, { method: 'POST', headers: apiHeaders() });
      if (epoch !== spaceEpoch) return;
      if (!res.ok) throw new Error();
      showToast(`已开始刷新「${src.name}」`);
      refreshConsole(true, true);
      scheduleLibraryRefresh(epoch, 1200);
    } catch {
      if (epoch !== spaceEpoch) return;
      showToast('刷新失败，请检查 Mac 服务', true);
    }
  };

  $('smDeleteBtn').onclick = async () => {
    const epoch = spaceEpoch;
    const src = sourceMenuTarget;
    closeSourceMenu();
    if (!src) return;
    if (!confirm(`确定移除媒体库「${src.name}」并清理关联缓存？`)) return;
    const prefix = state.isPrivate ? '/api/private' : '/api';
    try {
      const res = await fetch(`${prefix}/sources/${src.id}/delete`, { method: 'POST', headers: apiHeaders() });
      if (epoch !== spaceEpoch) return;
      if (!res.ok) throw new Error();
      if (state.nav === 'source' && state.sourceId === src.id) {
        state.nav = 'home';
        state.sourceId = null;
        pushRoute(buildCurrentBrowsePath(), true);
      }
      showToast(`已移除「${src.name}」`);
      await loadAll(false);
    } catch {
      if (epoch !== spaceEpoch) return;
      showToast('移除失败，请重试', true);
    }
  };

  const addSrcState = {
    kind: 'smb',
    contentType: 'mixed',
    editingSourceId: null,
    editingHasPassword: false,
    busy: false
  };

  function defaultPortForProto(kind, useTls) {
    if (kind === 'smb') return 445;
    if (kind === 'webdav') return useTls ? 5006 : 5005;
    if (kind === 'ftps' || kind === 'ftp') return 21;
    if (kind === 'nfs') return 2049;
    return 0;
  }

  function updateAddSourceFormUI() {
    const k = addSrcState.kind;
    const isLocal = k === 'local';
    const moreKinds = ['ftps', 'ftp', 'nfs'];
    const isMore = moreKinds.includes(k);

    $('asProtoBar').querySelectorAll('.proto-tab[data-proto]').forEach(b => {
      b.classList.toggle('active', b.dataset.proto === k);
    });
    const moreBtn = $('asMoreProtoBtn');
    const labels = { ftps: 'FTPS ▾', ftp: 'FTP ▾', nfs: 'NFS ▾' };
    moreBtn.textContent = isMore ? labels[k] : '更多协议 ▾';
    moreBtn.classList.toggle('active', isMore);
    $('asMoreProtoMenu').querySelectorAll('[data-more-proto]').forEach(opt => {
      opt.classList.toggle('selected', opt.dataset.moreProto === k);
    });

    if ($('asLocalSection')) $('asLocalSection').style.display = isLocal ? 'flex' : 'none';
    $('asRemoteSection').style.display = isLocal ? 'none' : 'flex';
    if (!isLocal) {
      const urlHints = {
        smb: '例如：smb://192.168.1.100/download',
        webdav: '例如：https://192.168.1.100:5006/download',
        ftps: '例如：ftps://192.168.1.100:21/download',
        ftp: '例如：ftp://192.168.1.100:21/download',
        nfs: '例如：nfs://192.168.1.100/fs/1000/nfs'
      };
      $('asQuickUrl').placeholder = urlHints[k] || '';
      const dp = defaultPortForProto(k, $('asUseTls').checked);
      $('asPort').placeholder = String(dp);

      const needShare = (k === 'smb' || k === 'nfs');
      $('asShareWrap').style.display = needShare ? 'block' : 'none';
      if (k === 'smb') {
        $('asShareLabel').textContent = '共享文件夹（必填）';
        $('asShare').placeholder = 'NAS 共享根名，如 download';
        $('asSubpathLabel').textContent = '子目录（可选）';
        $('asSubpath').placeholder = '可选，如 Movies';
      } else if (k === 'nfs') {
        $('asShareLabel').textContent = '导出路径（必填）';
        $('asShare').placeholder = '如 /volume1/video';
        $('asSubpathLabel').textContent = '子目录（可选）';
        $('asSubpath').placeholder = '可选';
      } else {
        $('asSubpathLabel').textContent = '远程目录（可选）';
        $('asSubpath').placeholder = '可选，如 /download';
      }

      const showTls = (k === 'webdav' || k === 'ftps');
      $('asTlsRow').style.display = showTls ? 'flex' : 'none';
      $('asHttpsWrap').style.display = (k === 'webdav') ? 'inline-flex' : 'none';
      $('asInsecureWrap').style.display = (k === 'ftps' || $('asUseTls').checked) ? 'inline-flex' : 'none';
      $('asAuthRow').style.display = (k === 'nfs') ? 'none' : 'flex';
      $('asUsername').placeholder = (k === 'smb') ? '留空则访客登录' : '留空则匿名';
      $('asPassword').placeholder = (addSrcState.editingSourceId && addSrcState.editingHasPassword)
        ? '留空则保持原密码不变'
        : '输入密码';
    }
    updateAddSourcePreview();
  }

  function updateAddSourcePreview() {
    const k = addSrcState.kind;
    if (k === 'local') { $('asPreview').style.display = 'none'; return; }
    const h = $('asHost').value.trim();
    if (!h) { $('asPreview').style.display = 'none'; return; }
    const useTls = k === 'ftps' ? true : (k === 'webdav' ? $('asUseTls').checked : false);
    const dp = defaultPortForProto(k, useTls);
    const p = parseInt($('asPort').value.trim(), 10) || dp;
    let sh = $('asShare').value.trim();
    let sub = $('asSubpath').value.trim().replace(/^[/\\]+|[/\\]+$/g, '');
    let out = '';
    if (k === 'smb') {
      const parts = sh.replace(/\\/g, '/').replace(/^\/+|\/+$/g, '').split('/').filter(Boolean);
      const first = parts[0] || '<共享文件夹>';
      const extra = parts.slice(1).join('/');
      const mergedSub = extra ? (sub ? `${extra}/${sub}` : extra) : sub;
      out = `smb://${h}${p === 445 ? '' : ':' + p}/${first}${mergedSub ? '/' + mergedSub : ''}`;
    } else if (k === 'webdav') {
      const std = useTls ? 443 : 80;
      out = `${useTls ? 'https' : 'http'}://${h}${p === std ? '' : ':' + p}/${sub}`;
    } else if (k === 'ftps' || k === 'ftp') {
      out = `${k}://${h}${p === 21 ? '' : ':' + p}/${sub}`;
    } else if (k === 'nfs') {
      const exp = sh ? (sh.startsWith('/') ? sh : '/' + sh) : '/<导出路径>';
      out = `nfs://${h}${exp.replace(/\/+$/, '') || '/'}${sub ? '/' + sub : ''}`;
    }
    $('asPreviewText').textContent = out;
    $('asPreview').style.display = 'flex';
  }

  function parseWebQuickUrl(raw) {
    const text = (raw || '').trim();
    const m = text.match(/^(smb|https|http|davs|dav|ftps|ftp|nfs):\/\/(.+)$/i);
    if (!m) return;
    const scheme = m[1].toLowerCase();
    let kind = 'smb';
    let useTls = false;
    if (scheme === 'https' || scheme === 'davs') { kind = 'webdav'; useTls = true; }
    else if (scheme === 'http' || scheme === 'dav') { kind = 'webdav'; useTls = false; }
    else if (scheme === 'ftps') { kind = 'ftps'; useTls = true; }
    else if (scheme === 'ftp') { kind = 'ftp'; useTls = false; }
    else if (scheme === 'nfs') { kind = 'nfs'; }

    try {
      const normUrl = new URL(text.replace(/^(smb|davs|dav|ftps|nfs):\/\//i, 'http://'));
      addSrcState.kind = kind;
      $('asUseTls').checked = useTls;
      $('asHost').value = normUrl.hostname;
      const port = normUrl.port ? parseInt(normUrl.port, 10) : defaultPortForProto(kind, useTls);
      $('asPort').value = String(port);
      if (normUrl.username) $('asUsername').value = decodeURIComponent(normUrl.username);
      if (normUrl.password) $('asPassword').value = decodeURIComponent(normUrl.password);
      const decodedPath = decodeURIComponent(normUrl.pathname || '').replace(/^\/+|\/+$/g, '');
      if (kind === 'smb') {
        const segs = decodedPath.split('/').filter(Boolean);
        $('asShare').value = segs[0] || '';
        $('asSubpath').value = segs.slice(1).join('/');
      } else if (kind === 'nfs') {
        $('asShare').value = decodedPath ? '/' + decodedPath : '';
        $('asSubpath').value = '';
      } else {
        $('asSubpath').value = decodedPath;
      }
      updateAddSourceFormUI();
    } catch {}
  }

  function openAddSourceModal() {
    closeMobileDrawer();
    addSrcState.kind = 'smb';
    addSrcState.contentType = 'mixed';
    addSrcState.editingSourceId = null;
    $('asMoveNotice').style.display = 'none';
    addSrcState.editingHasPassword = false;
    addSrcState.busy = false;
    $('asModalTitle').textContent = state.isPrivate ? '添加隐私媒体库' : '添加媒体库';
    $('asPrivBadge').style.display = state.isPrivate ? 'inline-block' : 'none';
    $('asQuickUrl').value = '';
    $('asHost').value = '';
    $('asPort').value = '445';
    $('asShare').value = '';
    $('asSubpath').value = '';
    $('asUsername').value = '';
    $('asPassword').value = '';
    if ($('asLocalPath')) $('asLocalPath').value = '';
    $('asDisplayName').value = '';
    $('asUseTls').checked = true;
    $('asAllowInsecure').checked = true;
    $('asError').style.display = 'none';
    $('asSubmitBtn').disabled = false;
    $('asSubmitBtn').textContent = '连接并添加';
    $('asTypeBar').querySelectorAll('.proto-tab').forEach(b => b.classList.toggle('active', b.dataset.ctype === 'mixed'));
    updateAddSourceFormUI();
    $('addSourceModal').classList.add('open');
  }

  function openEditSourceModal(src) {
    if (!src) return;
    closeMobileDrawer();
    const kindRaw = src.kindRaw || 'smb';
    if (kindRaw === 'local') {
      showToast('本地目录媒体库仅支持在 Mac 端应用中修改', true);
      return;
    }
    const ctype = src.contentType || 'mixed';
    addSrcState.kind = kindRaw;
    addSrcState.contentType = ctype;
    addSrcState.editingSourceId = src.id;
    $('asMoveNotice').style.display = 'block';
    addSrcState.editingHasPassword = !!src.hasPassword;
    addSrcState.busy = false;
    $('asModalTitle').textContent = state.isPrivate ? '编辑隐私媒体库' : '编辑媒体库';
    $('asPrivBadge').style.display = state.isPrivate ? 'inline-block' : 'none';
    $('asQuickUrl').value = '';
    $('asHost').value = src.host || '';
    const useTls = kindRaw === 'ftps' ? true : !!src.useTLS;
    $('asUseTls').checked = useTls;
    $('asAllowInsecure').checked = src.allowInsecureTLS !== false;
    $('asPort').value = String(src.port > 0 ? src.port : defaultPortForProto(kindRaw, useTls));
    $('asShare').value = src.share || '';
    $('asSubpath').value = src.subpath || '';
    $('asUsername').value = src.username || '';
    $('asPassword').value = '';
    if ($('asLocalPath')) $('asLocalPath').value = src.localPath || '';
    $('asDisplayName').value = src.name || '';
    $('asError').style.display = 'none';
    $('asSubmitBtn').disabled = false;
    $('asSubmitBtn').textContent = '保存修改';
    $('asTypeBar').querySelectorAll('.proto-tab').forEach(b => b.classList.toggle('active', b.dataset.ctype === ctype));
    updateAddSourceFormUI();
    $('addSourceModal').classList.add('open');
  }

  function closeAddSourceModal() {
    if (addSrcState.busy) return;
    $('addSourceModal').classList.remove('open');
  }

  $('addSourceTopBtn').onclick = openAddSourceModal;
  $('addSourceSideBtn').onclick = openAddSourceModal;
  $('asCloseBtn').onclick = closeAddSourceModal;
  $('asCancelBtn').onclick = closeAddSourceModal;
  $('addSourceModal').onclick = (e) => { if (e.target === $('addSourceModal')) closeAddSourceModal(); };

  $('asProtoBar').querySelectorAll('.proto-tab[data-proto]').forEach(btn => {
    btn.onclick = () => {
      addSrcState.kind = btn.dataset.proto;
      $('asUseTls').checked = (addSrcState.kind === 'webdav');
      $('asPort').value = String(defaultPortForProto(addSrcState.kind, $('asUseTls').checked));
      $('asError').style.display = 'none';
      updateAddSourceFormUI();
    };
  });
  $('asMoreProtoBtn').onclick = (e) => {
    e.stopPropagation();
    $('asMoreProtoMenu').classList.toggle('open');
  };
  $('asMoreProtoMenu').querySelectorAll('[data-more-proto]').forEach(opt => {
    opt.onclick = () => {
      const val = opt.dataset.moreProto;
      $('asMoreProtoMenu').classList.remove('open');
      addSrcState.kind = val;
      $('asUseTls').checked = (val === 'ftps');
      $('asPort').value = String(defaultPortForProto(val, val === 'ftps'));
      $('asError').style.display = 'none';
      updateAddSourceFormUI();
    };
  });
  $('asTypeBar').querySelectorAll('.proto-tab').forEach(btn => {
    btn.onclick = () => {
      addSrcState.contentType = btn.dataset.ctype;
      $('asTypeBar').querySelectorAll('.proto-tab').forEach(b => b.classList.toggle('active', b === btn));
    };
  });
  $('asUseTls').onchange = () => {
    if (addSrcState.kind === 'webdav') {
      const cur = $('asPort').value.trim();
      if (!cur || cur === '5006' || cur === '5005' || cur === '443' || cur === '80') {
        $('asPort').value = $('asUseTls').checked ? '5006' : '5005';
      }
    }
    updateAddSourceFormUI();
  };
  $('asQuickUrl').oninput = (e) => parseWebQuickUrl(e.target.value);
  $('asHost').oninput = (e) => {
    if (e.target.value.includes('://')) {
      parseWebQuickUrl(e.target.value);
    } else {
      $('asQuickUrl').value = '';
      updateAddSourcePreview();
    }
  };
  ['asPort', 'asShare', 'asSubpath'].forEach(id => {
    $(id).oninput = () => {
      $('asQuickUrl').value = '';
      updateAddSourcePreview();
    };
  });

  $('asSubmitBtn').onclick = async () => {
    const epoch = spaceEpoch;
    if (addSrcState.busy) return;
    const k = addSrcState.kind;
    const payload = {
      kind: k,
      contentType: addSrcState.contentType,
      name: $('asDisplayName').value.trim()
    };
    if (k === 'local') {
      showToast('本地目录媒体库仅支持在 Mac 端应用中管理', true);
      return;
    } else {
      payload.host = $('asHost').value.trim();
      payload.port = parseInt($('asPort').value.trim(), 10) || defaultPortForProto(k, $('asUseTls').checked);
      payload.shareOrExport = $('asShare').value.trim();
      payload.subpath = $('asSubpath').value.trim();
      payload.username = $('asUsername').value.trim();
      payload.password = $('asPassword').value;
      payload.useTLS = k === 'ftps' ? true : (k === 'webdav' ? $('asUseTls').checked : false);
      payload.allowInsecureTLS = $('asAllowInsecure').checked;
      if (!payload.host) {
        $('asError').textContent = '请填写主机 / IP 地址';
        $('asError').style.display = 'block';
        return;
      }
      if ((k === 'smb' || k === 'nfs') && !payload.shareOrExport) {
        $('asError').textContent = k === 'smb' ? '请填写 NAS 的 SMB 共享文件夹名（如 download）' : '请填写 NFS 导出路径（如 /volume1/video）';
        $('asError').style.display = 'block';
        return;
      }
    }

    const isEdit = !!addSrcState.editingSourceId;
    addSrcState.busy = true;
    $('asError').style.display = 'none';
    $('asSubmitBtn').disabled = true;
    $('asSubmitBtn').textContent = isEdit ? '正在保存...' : '正在连接并扫描...';

    const prefix = state.isPrivate ? '/api/private' : '/api';
    const endpoint = isEdit ? `${prefix}/sources/${addSrcState.editingSourceId}/update` : `${prefix}/sources`;
    try {
      const res = await fetch(endpoint, {
        method: 'POST',
        headers: apiHeaders({ 'Content-Type': 'application/json' }),
        body: JSON.stringify(payload)
      });
      const d = await res.json().catch(() => ({}));
      if (epoch !== spaceEpoch) return;
      if (!res.ok) {
        $('asError').textContent = d.error || `${isEdit ? '保存' : '添加'}失败（HTTP ${res.status}）`;
        $('asError').style.display = 'block';
      } else {
        addSrcState.busy = false;
        addSrcState.editingSourceId = null;
        $('addSourceModal').classList.remove('open');
        const summary = isEdit
          ? `已保存「${d.name || '媒体库'}」`
          : `已添加「${d.name || '媒体库'}」，共索引 ${d.itemCount ?? 0} 个文件`;
        showToast(d.skippedCount ? `${summary}，跳过 ${d.skippedCount} 个不可访问的路径，已保留原记录` : summary);
        refreshConsole(true, true);
        await loadAll(false);
        // Follow-up refresh to display newly generated background thumbnails
        scheduleLibraryRefresh(epoch, 3500);
        return;
      }
    } catch {
      if (epoch !== spaceEpoch) return;
      $('asError').textContent = '无法连接 Mac 服务，请检查网络或确认 Lumina 正在运行';
      $('asError').style.display = 'block';
    } finally {
      if (epoch === spaceEpoch) {
        addSrcState.busy = false;
        $('asSubmitBtn').disabled = false;
        $('asSubmitBtn').textContent = isEdit ? '保存修改' : '连接并添加';
      }
    }
  };

  $('content').addEventListener('click', e => {
    const el = e.target.closest('[data-folder-more],[data-more-id],[data-play-id],[data-open-source],[data-folder-path],[data-crumb-path],[data-series-id]');
    if (!el) return;
    if (el.hasAttribute('data-folder-more')) {
      e.stopPropagation();
      const entry = renderedFolderMap.get(el.dataset.folderMore);
      if (!entry) return;
      if (folderMenuTarget && folderMenuTarget.folder.path === entry.folder.path && $('folderMenu').classList.contains('open')) {
        closeFolderMenu();
      } else {
        openFolderMenu(entry, el);
      }
      return;
    }
    if (el.hasAttribute('data-more-id')) {
      e.stopPropagation();
      const item = state.lib?.byId?.get(el.dataset.moreId) || (state.lib.allItems || []).find(i => i.id === el.dataset.moreId);
      if (!item) return;
      if (cardMenuItem && cardMenuItem.id === item.id && $('cardMenu').classList.contains('open')) {
        closeCardMenu();
      } else {
        openCardMenu(item, el);
      }
      return;
    }
    if (el.hasAttribute('data-play-id')) {
      const id = el.dataset.playId;
      const fromZero = el.dataset.fromZero === '1';
      const item = state.lib?.byId?.get(id) || (state.lib.allItems || []).find(i => i.id === id);
      requestPlayItem(item, fromZero);
      return;
    }
    if (el.hasAttribute('data-open-source')) {
      state.nav = 'source';
      state.sourceId = el.dataset.openSource;
      state.sourceFolderPath = '';
      state.selectedSeries = null;
      pushRoute(buildCurrentBrowsePath());
      updateNavHighlight();
      renderMain();
      return;
    }
    if (el.hasAttribute('data-folder-path')) {
      state.sourceFolderPath = el.dataset.folderPath;
      renderMain();
      return;
    }
    if (el.hasAttribute('data-crumb-path')) {
      state.sourceFolderPath = el.dataset.crumbPath;
      renderMain();
      return;
    }
    if (el.hasAttribute('data-series-id')) {
      const sid = el.dataset.seriesId;
      const s = (state.lib.series || []).find(g => g.id === sid);
      state.selectedSeries = sid;
      state.selectedSeason = s?.seasons?.[0] || 1;
      pushRoute(buildCurrentBrowsePath());
      renderMain();
      return;
    }
  });

  // --- Photo Lightbox (with Prev/Next Album Navigation & Delete) ---
  let lightboxItem = null;
  let lightboxPhotos = [];
  let lightboxIndex = 0;

  function renderLightboxCurrent() {
    if (!lightboxPhotos.length || lightboxIndex < 0 || lightboxIndex >= lightboxPhotos.length) {
      closePhotoLightbox();
      return;
    }
    const item = lightboxPhotos[lightboxIndex];
    lightboxItem = item;
    $('lightboxTitle').textContent = item.title;
    $('lightboxCounter').textContent = lightboxPhotos.length > 1 ? `${lightboxIndex + 1} / ${lightboxPhotos.length}` : '';
    $('lightboxPrevBtn')?.classList.toggle('hidden', lightboxIndex <= 0);
    $('lightboxNextBtn')?.classList.toggle('hidden', lightboxIndex >= lightboxPhotos.length - 1);
    const img = $('lightboxImg');
    img.onerror = () => showToast('照片加载失败', true);
    img.src = state.isPrivate
      ? `/api/private/photo/${item.id}?pt=${encodeURIComponent(state.privateToken)}`
      : `/api/photo/${item.id}`;
    $('lightbox').classList.add('open');
  }

  function closePhotoLightbox() {
    lightboxItem = null;
    lightboxPhotos = [];
    lightboxIndex = 0;
    $('lightbox')?.classList.remove('open');
    const img = $('lightboxImg');
    img.onerror = null;
    img.removeAttribute('src');
  }

  function stepPhotoLightbox(delta) {
    const next = lightboxIndex + delta;
    if (next < 0 || next >= lightboxPhotos.length) return;
    lightboxIndex = next;
    renderLightboxCurrent();
  }

  function openPhotoLightbox(item) {
    const allItems = state.lib?.allItems || [];
    let pool = (state.nav === 'source' && state.sourceId)
      ? allItems.filter(i => i.mediaKind === 'photo' && i.sourceId === state.sourceId)
      : allItems.filter(i => i.mediaKind === 'photo');
    if (!pool.some(p => p.id === item.id)) pool = [item];
    lightboxPhotos = pool;
    lightboxIndex = Math.max(0, pool.findIndex(p => p.id === item.id));
    renderLightboxCurrent();
  }

  $('closeLightboxBtn').onclick = closePhotoLightbox;
  $('lightboxPrevBtn').onclick = () => stepPhotoLightbox(-1);
  $('lightboxNextBtn').onclick = () => stepPhotoLightbox(1);
  let lbTouchStartX = null;
  let lbTouchStartY = null;
  $('lightbox').addEventListener('touchstart', (e) => {
    if (e.touches.length !== 1) return;
    lbTouchStartX = e.touches[0].clientX;
    lbTouchStartY = e.touches[0].clientY;
  }, { passive: true });
  $('lightbox').addEventListener('touchend', (e) => {
    if (lbTouchStartX === null || e.changedTouches.length !== 1) return;
    const dx = e.changedTouches[0].clientX - lbTouchStartX;
    const dy = e.changedTouches[0].clientY - lbTouchStartY;
    lbTouchStartX = null;
    lbTouchStartY = null;
    if (Math.abs(dx) > 48 && Math.abs(dx) > Math.abs(dy) * 1.3) {
      stepPhotoLightbox(dx < 0 ? 1 : -1);
    }
  }, { passive: true });
  $('lightboxDeleteBtn').onclick = () => {
    const it = lightboxItem;
    if (!it) return;
    openDeleteModal([it], `删除照片「${it.title}」`, (deletedIds) => {
      const delSet = new Set(deletedIds);
      lightboxPhotos = lightboxPhotos.filter(p => !delSet.has(p.id));
      if (!lightboxPhotos.length) {
        closePhotoLightbox();
      } else {
        lightboxIndex = Math.min(lightboxIndex, lightboxPhotos.length - 1);
        renderLightboxCurrent();
      }
    });
  };

  // --- Web Player (with persisted volume / mute / speed & offset-synced subtitles) ---
  const WEB_PREF_VOL = 'lumina.web.volume';
  const WEB_PREF_MUTED = 'lumina.web.muted';
  const WEB_PREF_SPEED = 'lumina.web.speed';
  const WEB_PREF_SUB_OFF = 'lumina.web.subOff';
  const WEB_PREF_SUB_SIZE = 'lumina.web.subSize';
  const SUB_SIZE_LABELS = { sm: '小', md: '中', lg: '大' };

  function applyWebSubSize(size) {
    const valid = ['sm', 'md', 'lg'].includes(size) ? size : 'md';
    videoEl.classList.remove('sub-sm', 'sub-md', 'sub-lg');
    videoEl.classList.add('sub-' + valid);
    if ($('subSizeSelect')) $('subSizeSelect').value = valid;
    if ($('wpmSubSizeBtn')) $('wpmSubSizeBtn').textContent = `字幕大小：${SUB_SIZE_LABELS[valid]}`;
    try { localStorage.setItem(WEB_PREF_SUB_SIZE, valid); } catch {}
  }

  function loadWebPlayerPrefs() {
    try {
      const v = parseFloat(localStorage.getItem(WEB_PREF_VOL));
      if (Number.isFinite(v) && v >= 0 && v <= 1) {
        videoEl.volume = v;
        $('volSlider').value = String(v);
      }
      const m = localStorage.getItem(WEB_PREF_MUTED) === '1';
      videoEl.muted = m || videoEl.volume === 0;
      $('muteBtn').innerHTML = videoEl.muted ? ICON_MUTE : ICON_VOL;
      const spd = localStorage.getItem(WEB_PREF_SPEED);
      if (spd && Array.from($('speedSelect').options).some(o => o.value === spd)) {
        $('speedSelect').value = spd;
        videoEl.playbackRate = Number(spd) || 1;
      }
      applyWebSubSize(localStorage.getItem(WEB_PREF_SUB_SIZE) || 'md');
    } catch {
      applyWebSubSize('md');
    }
  }

  function saveWebAudioPrefs() {
    try {
      localStorage.setItem(WEB_PREF_VOL, String(videoEl.volume));
      localStorage.setItem(WEB_PREF_MUTED, videoEl.muted ? '1' : '0');
    } catch {}
  }

  function saveWebSpeedPref(val) {
    try {
      localStorage.setItem(WEB_PREF_SPEED, String(val));
    } catch {}
  }

  let liveSubAbort = null;
  let liveSubSeq = 0;

  function stopLiveSubtitleStream() {
    liveSubSeq++;
    if (liveSubAbort) {
      try { liveSubAbort.abort(); } catch {}
      liveSubAbort = null;
    }
  }

  function parseVTTTimestampSec(token) {
    const clean = String(token || '').trim().replace(',', '.');
    const parts = clean.split(':');
    if (parts.length === 3) {
      const h = Number(parts[0]), m = Number(parts[1]), s = Number(parts[2]);
      return (Number.isFinite(h) && Number.isFinite(m) && Number.isFinite(s)) ? (h * 3600 + m * 60 + s) : null;
    }
    if (parts.length === 2) {
      const m = Number(parts[0]), s = Number(parts[1]);
      return (Number.isFinite(m) && Number.isFinite(s)) ? (m * 60 + s) : null;
    }
    return null;
  }

  function appendVTTCueBlock(textTrack, rawBlock) {
    const trimmed = rawBlock.trim();
    if (!trimmed || trimmed.startsWith('WEBVTT') || trimmed.startsWith('NOTE') || trimmed.startsWith('STYLE') || trimmed.startsWith('REGION')) return;
    const lines = trimmed.split('\n');
    const arrowIdx = lines.findIndex(l => l.includes('-->'));
    if (arrowIdx < 0) return;
    const parts = lines[arrowIdx].split('-->');
    if (parts.length !== 2) return;
    const start = parseVTTTimestampSec(parts[0]);
    const endToken = parts[1].trim().split(/\s+/)[0];
    const end = parseVTTTimestampSec(endToken);
    if (start === null || end === null || end <= start) return;
    const body = lines.slice(arrowIdx + 1).join('\n').trim();
    if (!body) return;
    try {
      const CueCtor = window.VTTCue || window.TextTrackCue;
      if (CueCtor) textTrack.addCue(new CueCtor(start, end, body));
    } catch {}
  }

  function clearAllVideoSubtitles() {
    stopLiveSubtitleStream();
    for (let i = 0; i < videoEl.textTracks.length; i++) {
      const tt = videoEl.textTracks[i];
      tt.mode = 'disabled';
      if (tt.cues) {
        while (tt.cues.length > 0) {
          try { tt.removeCue(tt.cues[0]); } catch { break; }
        }
      }
    }
    videoEl.querySelectorAll('track').forEach(t => t.remove());
  }

  function applySelectedSubtitleTrack() {
    clearAllVideoSubtitles();
    const idx = Number($('subtitleSelect').value);
    const hasSub = Number.isFinite(idx) && idx >= 0;
    if ($('subSizeSelect')) $('subSizeSelect').style.display = hasSub ? '' : 'none';
    if (!hasSub) return;
    const sub = (state.currentSubtitles || []).find(s => s.index === idx);
    if (!sub) return;

    const sep = sub.url.includes('?') ? '&' : '?';
    if (sub.embedded && typeof videoEl.addTextTrack === 'function') {
      const seq = ++liveSubSeq;
      const ctrl = new AbortController();
      liveSubAbort = ctrl;
      const startAt = state.isTranscoded ? Math.max(0, state.streamOffset || 0) : Math.max(0, videoEl.currentTime || 0);
      const params = new URLSearchParams();
      params.set('live', '1');
      if (typeof webClientSessionId === 'string' && webClientSessionId) params.set('sid', webClientSessionId);
      if (startAt > 0.5) params.set('offset', startAt.toFixed(2));
      if (!state.isTranscoded) params.set('copyts', '1');
      const liveUrl = `${sub.url}${sep}${params.toString()}`;
      const textTrack = videoEl.addTextTrack('subtitles', sub.label, sub.language || 'zh');
      textTrack.mode = 'showing';
      fetch(liveUrl, { headers: apiHeaders(), signal: ctrl.signal }).then(async res => {
        if (!res.ok || !res.body || seq !== liveSubSeq) return;
        const reader = res.body.getReader();
        const decoder = new TextDecoder('utf-8');
        let buf = '';
        while (true) {
          const { value, done } = await reader.read();
          if (seq !== liveSubSeq) { try { reader.cancel(); } catch {} return; }
          if (value) {
            buf += decoder.decode(value, { stream: true }).replace(/\r\n/g, '\n').replace(/\r/g, '\n');
            let splitAt;
            while ((splitAt = buf.indexOf('\n\n')) >= 0) {
              const block = buf.slice(0, splitAt);
              buf = buf.slice(splitAt + 2);
              appendVTTCueBlock(textTrack, block);
            }
          }
          if (done) {
            buf += decoder.decode();
            if (buf.trim()) appendVTTCueBlock(textTrack, buf);
            break;
          }
        }
      }).catch(() => {});
      return;
    }

    const offset = (state.isTranscoded && state.streamOffset > 0.1) ? state.streamOffset.toFixed(2) : '';
    const track = document.createElement('track');
    track.kind = 'subtitles';
    track.label = sub.label;
    track.srclang = sub.language || 'zh';
    track.src = offset ? `${sub.url}${sep}offset=${encodeURIComponent(offset)}` : sub.url;
    track.default = true;
    const activate = () => {
      if (!track.isConnected) return;
      for (let i = 0; i < videoEl.textTracks.length; i++) {
        videoEl.textTracks[i].mode = (videoEl.textTracks[i] === track.track) ? 'showing' : 'disabled';
      }
      if (track.track) track.track.mode = 'showing';
    };
    track.addEventListener('load', activate, { once: true });
    videoEl.appendChild(track);
    activate();
  }

  function findNextEpisode(item) {
    if (item.mediaKind !== 'episode' || !item.seriesKey) return null;
    const s = (state.lib.series || []).find(g => g.id === item.seriesKey);
    if (!s) return null;
    const idx = s.episodes.findIndex(e => e.id === item.id);
    if (idx < 0) return null;
    for (let i = idx + 1; i < s.episodes.length; i++) {
      const candidate = s.episodes[i];
      if (!candidate.isDownloading && !candidate.isTempDownload) return candidate;
    }
    return null;
  }

  async function openPlayer(item, fromZero = false, opts = {}) {
    const updateUrl = opts.updateUrl !== false;
    const replaceUrl = opts.replaceUrl === true;
    state.playingItem = item;
    $('playerCastBtn').style.display = canCast(item) ? 'grid' : 'none';
    if (updateUrl) {
      pushRoute(buildWatchPath(item.id), replaceUrl);
    } else {
      syncDocumentTitle();
    }

    // Reset hover preview & HEVC fallback state for the newly opened item
    forceH264Fallback = false;
    activeHoverBucket = -1;
    displayedPreviewBucket = -1;
    $('seekbarPreview').classList.remove('loading');
    $('seekbarWrap')?.classList.remove('seek-committed');
    seekCommittedClientX = null;
    $('seekbarPreviewImg').classList.remove('loaded');
    $('seekbarPreviewImg').removeAttribute('src');
    $('autoplayGate').classList.remove('show');
    $('playerErrorGate').classList.remove('show');

    $('playerOverlay').classList.add('open');
    const needEpSuffix = item.episodeCode && !(item.title || '').includes(item.episodeCode);
    $('playerTitle').textContent = needEpSuffix ? `${item.title} · ${item.episodeCode}` : item.title;
    $('playerMeta').textContent = [item.sourceKind, item.resolutionBadge, item.videoCodec, item.audioCodec, item.formattedFileSize].filter(Boolean).join(' · ');

    const nextEp = findNextEpisode(item);
    $('nextEpBtn').style.display = nextEp ? 'grid' : 'none';
    $('nextEpBtn').onclick = () => nextEp && requestPlayItem(nextEp, false);

    loadWebPlayerPrefs();
    $('qualitySelect').value = 'original';
    const startAt = (opts.explicitStartSec !== null && opts.explicitStartSec !== undefined)
      ? Math.max(0, Math.floor(opts.explicitStartSec))
      : ((!fromZero && item.isInProgress) ? Math.floor(item.playbackPosition) : 0);

    // Fetch available subtitles asynchronously (sidecar + embedded MKV/MP4 text tracks)
    $('subtitleSelect').innerHTML = '<option value="-1">字幕：关闭</option>';
    if ($('subSizeSelect')) $('subSizeSelect').style.display = 'none';
    state.currentSubtitles = [];
    const subListUrl = state.isPrivate ? `/api/private/subtitles/${item.id}` : `/api/subtitles/${item.id}`;
    fetch(subListUrl, { headers: apiHeaders() }).then(r => r.json()).then(d => {
      if (state.playingItem !== item) return;
      state.currentSubtitles = d.subtitles || [];
      if (state.currentSubtitles.length) {
        $('subtitleSelect').innerHTML = '<option value="-1">字幕：关闭</option>' +
          state.currentSubtitles.map(s => `<option value="${s.index}">${esc(s.label)}</option>`).join('');
        let subOff = false;
        try { subOff = localStorage.getItem(WEB_PREF_SUB_OFF) === '1'; } catch {}
        if (!subOff) {
          const preferred = state.currentSubtitles.find(s => s.language === 'zh') || state.currentSubtitles[0];
          $('subtitleSelect').value = String(preferred.index);
          applySelectedSubtitleTrack();
        }
      }
    }).catch(() => {});

    startStreamAt(startAt);
    clearInterval(state.progressTimer);
    // Low-write SSD-friendly 25s periodic sync (immediate flushes happen on pause, seeked, ended, close, pagehide)
    state.progressTimer = setInterval(() => reportProgress(false), 25000);
  }

  let forceH264Fallback = false;
  let pendingDirectSeekHandler = null;
  function clearPendingDirectSeek() {
    if (pendingDirectSeekHandler) {
      videoEl.removeEventListener('loadedmetadata', pendingDirectSeekHandler);
      pendingDirectSeekHandler = null;
    }
  }

  let webStatsOpen = false;
  let webStatsTimer = null;

  function computeWebPlaybackDiagnostics() {
    const item = state.playingItem;
    if (!item) return null;
    const q = $('qualitySelect').value || 'original';
    const allowHEVC = !forceH264Fallback && browserSupportsHEVCFor(item);
    const useDirect = (q === 'original' && !forceH264Fallback && itemSupportsDirectPlay(item));
    const useRemux = (!useDirect && q === 'original' && !forceH264Fallback && itemSupportsRemux(item));
    const vc = String(item.videoCodec || '').toUpperCase();
    const ac = String(item.audioCodec || '').toUpperCase();
    const hdr = String(item.hdrType || '').toUpperCase();
    const isHEVC = (vc === 'HEVC' || vc === 'H.265' || vc === 'H265' || vc === 'X265');
    const isDV = (hdr === 'DV' || hdr.includes('DOLBY'));
    const ext = String(item.relativePath || '').split('.').pop()?.toLowerCase() || '';

    let mode = 'transcode';
    let label = '硬件转码';
    let reason = '浏览器不兼容源编码，已启用 Mac VideoToolbox 实时转码 H.264 + AAC';

    if (useDirect) {
      mode = 'direct';
      label = '原画直连';
      reason = `原文件 (${ext.toUpperCase() || 'MP4'} · ${vc || 'H.264'}${ac ? '/' + ac : ''}) 浏览器原生直解，零转码 0 CPU`;
    } else if (useRemux) {
      mode = 'remux';
      label = '无损封装';
      reason = isHEVC
        ? `HEVC 视频流无损直出 (-c:v copy / hvc1)，仅转封装容器与音频为 AAC`
        : `H.264 视频流无损直出 (-c:v copy)，仅转封装容器与音频为 AAC`;
    } else if (q !== 'original') {
      const qLabel = $('qualitySelect').selectedOptions?.[0]?.textContent || q;
      reason = `手动选择码率档位 (${qLabel})，Mac VideoToolbox 实时转码`;
    } else if (forceH264Fallback) {
      reason = '已触发 H.264 兼容回退（浏览器 HEVC 解码异常或手动开启兼容模式）';
    } else if (item.needsTimelineFix) {
      reason = '检测到视频时间戳表异常（B 帧缺 ctts），已自动转码重建时间轴';
    } else if (isDV) {
      reason = '杜比视界 (Dolby Vision) 浏览器不支持直放，已自动转码 H.264 避免偏色';
    } else if ((item.frameRate || 30) > 65) {
      reason = `高帧率源片 (${Math.round(item.frameRate)} fps) 已启用实时转码以保证浏览器流畅`;
    } else if (isHEVC && !allowHEVC) {
      reason = '当前浏览器未检测到硬件 HEVC 支持，已自动转码 H.264';
    }

    const dur = item.duration > 1 ? item.duration : (videoEl.duration || 0);
    const cur = effectiveCurrentTime();
    let bufAhead = 0;
    try {
      const relCur = videoEl.currentTime || 0;
      for (let i = 0; i < videoEl.buffered.length; i++) {
        if (videoEl.buffered.start(i) <= relCur + 0.5 && videoEl.buffered.end(i) >= relCur) {
          bufAhead = Math.max(0, videoEl.buffered.end(i) - relCur);
          break;
        }
      }
    } catch {}
    const pq = typeof videoEl.getVideoPlaybackQuality === 'function' ? videoEl.getVideoPlaybackQuality() : null;
    const dropped = pq ? `${pq.droppedVideoFrames ?? 0} / ${pq.totalVideoFrames ?? 0}` : '-';
    const outRes = (videoEl.videoWidth && videoEl.videoHeight) ? `${videoEl.videoWidth}×${videoEl.videoHeight}` : '-';
    const srcRes = (item.width && item.height) ? `${item.width}×${item.height}` : (item.resolutionBadge || '-');

    return {
      mode, label, reason, srcRes, outRes, dropped, bufAhead, dur, cur,
      sourceCodec: [item.videoCodec, item.hdrType, item.frameRate ? `${Number(item.frameRate).toFixed(1)} fps` : ''].filter(Boolean).join(' · ') || '-',
      audioCodec: item.audioCodec || '-',
      protocol: [item.sourceKind, item.sourceName].filter(Boolean).join(' · ') || '-',
      hevcSupport: browserHEVCCaps.main10 ? '支持 HEVC 8/10-bit' : (browserHEVCCaps.main8 ? '支持 HEVC 8-bit' : '不支持（回退 H.264）'),
      qualityLabel: $('qualitySelect').selectedOptions?.[0]?.textContent || q
    };
  }

  function updateWebPlayModeBadge() {
    const diag = computeWebPlaybackDiagnostics();
    const badge = $('playModeBadge');
    const labelEl = $('playModeLabel');
    if (!diag || !badge || !labelEl) return;
    badge.className = `play-mode-pill ${diag.mode}`;
    labelEl.textContent = diag.label;
    badge.title = `${diag.reason}（点击查看详细播放诊断）`;
    if (webStatsOpen) renderWebStatsPanel();
  }

  function renderWebStatsPanel() {
    const diag = computeWebPlaybackDiagnostics();
    const body = $('wsBody');
    const dot = $('wsModeDot');
    if (!diag || !body) return;
    if (dot) {
      dot.style.background = diag.mode === 'direct' ? '#4ade80' : (diag.mode === 'remux' ? '#38bdf8' : '#fb923c');
    }
    const rows = [
      ['播放链路', `${diag.label} (${diag.mode.toUpperCase()})`],
      ['触发原因', diag.reason],
      null,
      ['源文件', `${diag.srcRes} · ${diag.sourceCodec}`],
      ['实际输出', `${diag.outRes} · ${diag.qualityLabel}`],
      ['音轨信息', diag.audioCodec],
      ['丢帧统计', diag.dropped],
      null,
      ['已缓冲', `+${diag.bufAhead.toFixed(1)}s`],
      ['来源协议', diag.protocol],
      ['浏览器 HEVC', diag.hevcSupport]
    ];
    body.innerHTML = rows.map(r => r
      ? `<div class="ws-row"><span class="ws-k">${esc(r[0])}</span><span class="ws-v">${esc(r[1])}</span></div>`
      : `<div class="ws-sep"></div>`
    ).join('');
  }

  function setWebStatsOpen(open) {
    webStatsOpen = !!open;
    $('webStatsPanel')?.classList.toggle('open', webStatsOpen);
    $('playerStatsBtn')?.classList.toggle('active', webStatsOpen);
    clearInterval(webStatsTimer);
    webStatsTimer = null;
    if (webStatsOpen) {
      renderWebStatsPanel();
      webStatsTimer = setInterval(renderWebStatsPanel, 1000);
    } else if ($('wsBody')) {
      $('wsBody').innerHTML = '';
    }
  }

  function copyTextReliable(text) {
    if (navigator.clipboard && window.isSecureContext) {
      return navigator.clipboard.writeText(text).then(() => true).catch(() => fallbackCopyText(text));
    }
    return Promise.resolve(fallbackCopyText(text));
  }

  function fallbackCopyText(text) {
    try {
      const host = document.fullscreenElement || document.body;
      const ta = document.createElement('textarea');
      ta.value = text;
      ta.setAttribute('readonly', '');
      ta.style.position = 'fixed';
      ta.style.opacity = '0';
      ta.style.left = '-9999px';
      host.appendChild(ta);
      ta.select();
      const ok = document.execCommand('copy');
      host.removeChild(ta);
      return ok;
    } catch {
      return false;
    }
  }

  function copyWebDiagnostics() {
    const item = state.playingItem;
    const diag = computeWebPlaybackDiagnostics();
    if (!item || !diag) return;
    const lines = [
      'Lumina Web Playback Diagnostics',
      `Title: ${item.title}`,
      `Mode: ${diag.label} (${diag.mode})`,
      `Reason: ${diag.reason}`,
      `Source: ${diag.srcRes} | ${diag.sourceCodec} | Audio: ${diag.audioCodec}`,
      `Output: ${diag.outRes} | Quality: ${diag.qualityLabel} | Dropped: ${diag.dropped}`,
      `Buffer: +${diag.bufAhead.toFixed(1)}s | Time: ${fmtTime(diag.cur)} / ${fmtTime(diag.dur)}`,
      `Protocol: ${diag.protocol} | Browser HEVC: ${diag.hevcSupport}`
    ].join('\n');
    copyTextReliable(lines).then(ok => {
      showWebOSD(ok ? '已复制播放诊断信息' : '复制失败');
    });
  }

  function closeWebPlayerMenu() {
    $('webPlayerMenu')?.classList.remove('open');
  }

  function openWebPlayerMenu(clientX, clientY) {
    const menu = $('webPlayerMenu');
    const stage = $('playerStage');
    if (!menu || !stage || !state.playingItem) return;
    clearTimeout(pendingVideoClickTimer);
    pendingVideoClickTimer = null;
    $('wpmStatsBtn').textContent = webStatsOpen ? '隐藏播放统计信息 (I)' : '显示播放统计信息 (I)';
    $('wpmCompatBtn').textContent = forceH264Fallback ? '恢复默认自动画质模式' : '强制 H.264 硬件转码兼容模式';
    $('wpmMuteBtn').textContent = (videoEl.muted || videoEl.volume === 0) ? '取消静音 (M)' : '静音 (M)';
    menu.classList.add('open');
    const sr = stage.getBoundingClientRect();
    const mw = menu.offsetWidth || 204;
    const mh = menu.offsetHeight || 176;
    const x = Math.max(8, Math.min(sr.width - mw - 8, clientX - sr.left));
    const y = Math.max(8, Math.min(sr.height - mh - 8, clientY - sr.top));
    menu.style.left = `${x}px`;
    menu.style.top = `${y}px`;
  }

  $('playModeBadge').onclick = () => setWebStatsOpen(!webStatsOpen);
  $('playerStatsBtn').onclick = () => setWebStatsOpen(!webStatsOpen);
  $('wsCloseBtn').onclick = () => setWebStatsOpen(false);
  $('wsCopyBtn').onclick = copyWebDiagnostics;
  $('wpmStatsBtn').onclick = () => { closeWebPlayerMenu(); setWebStatsOpen(!webStatsOpen); };
  $('wpmCopyBtn').onclick = () => { closeWebPlayerMenu(); copyWebDiagnostics(); };
  $('wpmCompatBtn').onclick = () => {
    closeWebPlayerMenu();
    forceH264Fallback = !forceH264Fallback;
    showWebOSD(forceH264Fallback ? '已切至 H.264 兼容转码' : '已恢复自动画质策略');
    startStreamAt(effectiveCurrentTime());
  };
  if ($('wpmSubSizeBtn')) {
    $('wpmSubSizeBtn').onclick = () => {
      closeWebPlayerMenu();
      const order = ['sm', 'md', 'lg'];
      const cur = ($('subSizeSelect')?.value) || 'md';
      const next = order[(order.indexOf(cur) + 1) % order.length];
      applyWebSubSize(next);
      showWebOSD(`字幕大小：${SUB_SIZE_LABELS[next]}`);
    };
  }
  $('wpmMuteBtn').onclick = () => { closeWebPlayerMenu(); $('muteBtn').click(); };
  $('wpmFsBtn').onclick = () => { closeWebPlayerMenu(); $('fsBtn').click(); };
  $('playerStage').addEventListener('contextmenu', (e) => {
    if (!$('playerOverlay').classList.contains('open')) return;
    if (e.target.closest?.('.player-hud-top, .player-hud-bottom, .web-stats-panel, .web-player-menu')) return;
    e.preventDefault();
    openWebPlayerMenu(e.clientX, e.clientY);
  });
  $('playerStage').addEventListener('click', (e) => {
    if (!e.target.closest?.('#webPlayerMenu')) closeWebPlayerMenu();
  });

  function startStreamAt(seconds, silentLoading = false) {
    const item = state.playingItem;
    if (!item) return;
    const q = $('qualitySelect').value;
    const allowHEVC = !forceH264Fallback && browserSupportsHEVCFor(item);
    const useDirect = (q === 'original' && !forceH264Fallback && itemSupportsDirectPlay(item));
    state.isTranscoded = !useDirect;
    state.streamOffset = useDirect ? 0 : Math.max(0, seconds);
    updateWebPlayModeBadge();

    if (!silentLoading || !$('seekBlurBackdrop').classList.contains('show')) {
      $('playerLoadingText').textContent = '正在加载...';
      $('playerLoading').classList.add('show');
    }

    clearPendingDirectSeek();
    // Remove existing text tracks
    videoEl.querySelectorAll('track').forEach(t => t.remove());

    const ptQuery = state.isPrivate ? `&pt=${encodeURIComponent(state.privateToken)}` : '';
    const hevcQuery = allowHEVC ? '&hevc=1' : '';
    const apiPrefix = state.isPrivate ? '/api/private' : '/api';
    if (useDirect) {
      const targetSec = Math.max(0, seconds);
      if (targetSec > 0.5) {
        pendingDirectSeekHandler = () => {
          clearPendingDirectSeek();
          try {
            if (Number.isFinite(videoEl.duration) && videoEl.duration > 1) {
              videoEl.currentTime = Math.min(targetSec, Math.max(0, videoEl.duration - 1));
            } else {
              videoEl.currentTime = targetSec;
            }
          } catch {}
        };
        videoEl.addEventListener('loadedmetadata', pendingDirectSeekHandler, { once: true });
      }
      videoEl.src = state.isPrivate
        ? `${apiPrefix}/direct/${item.id}.mp4?pt=${encodeURIComponent(state.privateToken)}`
        : `${apiPrefix}/direct/${item.id}.mp4`;
    } else {
      const reqQ = (q === 'original' && forceH264Fallback) ? 'auto' : q;
      const sidQuery = `&sid=${encodeURIComponent(TAB_STREAM_SESSION_ID)}`;
      videoEl.src = `${apiPrefix}/transcode/${item.id}.mp4?ss=${state.streamOffset.toFixed(1)}&q=${encodeURIComponent(reqQ)}${hevcQuery}${sidQuery}${ptQuery}`;
    }
    videoEl.playbackRate = Number($('speedSelect').value) || 1;
    applySelectedSubtitleTrack();
    $('autoplayGate').classList.remove('show');
    $('playerErrorGate').classList.remove('show');
    const playPromise = videoEl.play();
    if (playPromise && typeof playPromise.catch === 'function') {
      playPromise.catch((err) => {
        if (err && err.name === 'NotAllowedError') {
          $('playerLoading').classList.remove('show');
          $('autoplayGate').classList.add('show');
          $('playPauseBtn').innerHTML = ICON_PLAY;
        }
      });
    }
  }

  function effectiveCurrentTime() {
    return state.isTranscoded ? (state.streamOffset + (videoEl.currentTime || 0)) : (videoEl.currentTime || 0);
  }

  let lastReportedPos = -1;
  let lastReportedAt = 0;
  function reportProgress(force = false, useKeepalive = false) {
    const item = state.playingItem;
    if (!item || (!force && videoEl.paused)) return;
    const pos = effectiveCurrentTime();
    if (pos < 2) return;
    const now = Date.now();
    if (!force && (now - lastReportedAt < 5000 || Math.abs(pos - lastReportedPos) < 10)) return;
    lastReportedPos = pos;
    lastReportedAt = now;
    postPlayback(item, 'progress', { position: pos, duration: item.duration || videoEl.duration || 0 },
      useKeepalive).catch(() => {});
  }
  window.addEventListener('pagehide', () => reportProgress(true, true));

  function clearPreviewObjectURLs() {
    for (const objUrl of previewCache.values()) {
      if (typeof objUrl === 'string' && objUrl.startsWith('blob:')) {
        URL.revokeObjectURL(objUrl);
      }
    }
    previewCache.clear();
    previewInFlight.clear();
    activeHoverBucket = -1;
    displayedPreviewBucket = -1;
  }

  function closePlayer(opts = {}) {
    const updateUrl = opts.updateUrl !== false;
    const reloadLibrary = opts.reloadLibrary !== false;
    const closedItem = state.playingItem;
    reportProgress(true);
    clearAllVideoSubtitles();
    lastReportedPos = -1;
    lastReportedAt = 0;
    clearInterval(state.progressTimer);
    clearPendingDirectSeek();
    clearTimeout(seekDebounceTimer);
    clearTimeout(previewDebounceTimer);
    clearTimeout(pendingVideoClickTimer);
    pendingVideoClickTimer = null;
    isHoveringWebHUD = false;
    pendingSeekTarget = null;
    setWebStatsOpen(false);
    closeWebPlayerMenu();
    clearPreviewObjectURLs();
    $('autoplayGate').classList.remove('show');
    $('playerErrorGate').classList.remove('show');
    $('seekBlurBackdrop').onload = null;
    $('seekBlurBackdrop').classList.remove('show');
    $('seekBlurBackdrop').removeAttribute('src');
    $('seekbarPreview').classList.remove('loading');
    $('seekbarWrap')?.classList.remove('seek-committed');
    seekCommittedClientX = null;
    $('seekbarPreviewImg').classList.remove('loaded');
    $('seekbarPreviewImg').removeAttribute('src');
    videoEl.pause();
    videoEl.removeAttribute('src');
    videoEl.load();
    $('playerOverlay').classList.remove('open');
    if ($('playerTitle')) $('playerTitle').textContent = '';
    if ($('playerMeta')) $('playerMeta').textContent = '';
    if ($('playModeBadge')) $('playModeBadge').title = '';
    state.playingItem = null;

    if (updateUrl) {
      if (!state.isPrivate && state.hasInternalBack && window.location.pathname.includes('/watch/')) {
        history.back();
        if (reloadLibrary) scheduleLibraryRefresh(spaceEpoch, 120);
        return;
      }
      // Direct entry to /watch/:id -> return cleanly to parent series or home route
      if (!state.isPrivate && closedItem?.mediaKind === 'episode' && closedItem.seriesKey) {
        state.nav = 'home';
        state.selectedSeries = closedItem.seriesKey;
        state.selectedSeason = closedItem.seasonNumber || 1;
      }
      pushRoute(buildCurrentBrowsePath(), false);
    } else {
      syncDocumentTitle();
    }
    if (reloadLibrary) loadAll(false);
  }

  const ICON_PLAY = '<svg viewBox="0 0 24 24" fill="currentColor"><path d="M7 5.2v13.6a1 1 0 0 0 1.5.86l11-6.8a1 1 0 0 0 0-1.72l-11-6.8A1 1 0 0 0 7 5.2z"/></svg>';
  const ICON_PAUSE = '<svg viewBox="0 0 24 24" fill="currentColor"><rect x="6" y="4" width="4" height="16" rx="1.2"/><rect x="14" y="4" width="4" height="16" rx="1.2"/></svg>';
  const ICON_VOL = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><polygon points="11 5 6 9 2 9 2 15 6 15 11 19 11 5" fill="currentColor" stroke="none"/><path d="M15.5 8.5a5 5 0 0 1 0 7"/><path d="M18.8 5.8a9 9 0 0 1 0 12.4"/></svg>';
  const ICON_MUTE = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><polygon points="11 5 6 9 2 9 2 15 6 15 11 19 11 5" fill="currentColor" stroke="none"/><line x1="22" y1="9" x2="16" y2="15"/><line x1="16" y1="9" x2="22" y2="15"/></svg>';

  let hudTimer = null;
  let osdTimer = null;
  let seekDebounceTimer = null;
  let pendingSeekTarget = null;
  let previewDebounceTimer = null;
  let lastPreviewFetchAt = 0;
  let seekCommittedClientX = null;
  let activeHoverBucket = -1;
  let displayedPreviewBucket = -1;
  const previewCache = new Map();
  const previewInFlight = new Set();

  function showWebOSD(text) {
    const el = $('webOsd');
    el.textContent = text;
    el.classList.add('show');
    clearTimeout(osdTimer);
    osdTimer = setTimeout(() => el.classList.remove('show'), 950);
  }

  function quantizedBucket(sec, dur) {
    const step = (dur > 0 && dur < 600) ? 5 : 10;
    const c = Math.max(0, dur > 1 ? Math.min(sec, dur - 1) : sec);
    return Math.floor(c / step) * step;
  }

  function previewURLFor(item, bucket) {
    return state.isPrivate
      ? `/api/private/preview/${item.id}?t=${bucket}&pt=${encodeURIComponent(state.privateToken)}`
      : `/api/preview/${item.id}?t=${bucket}`;
  }

  function isTargetInVideoBuffer(targetAbsSec) {
    const rel = state.isTranscoded ? (targetAbsSec - state.streamOffset) : targetAbsSec;
    if (rel < 0) return false;
    for (let i = 0; i < videoEl.buffered.length; i++) {
      const s = videoEl.buffered.start(i);
      const e = videoEl.buffered.end(i);
      if (rel >= s && rel <= e - 0.35) return true;
    }
    return false;
  }

  const TAB_STREAM_SESSION_ID = (typeof crypto !== 'undefined' && crypto.randomUUID)
    ? crypto.randomUUID()
    : `${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 10)}`;

  function seekSmart(targetAbsSec, osdLabel, immediate = false, debounceMs = 240, allowRemoteBlur = !immediate) {
    const item = state.playingItem;
    if (!item) return;
    const dur = item.duration > 1 ? item.duration : (videoEl.duration || 0);
    const clamped = Math.max(0, dur > 1 ? Math.min(targetAbsSec, dur - 0.5) : targetAbsSec);

    if (osdLabel) showWebOSD(osdLabel);

    // 1. Direct Play or inside transcoded browser RAM buffer -> INSTANT 0ms seek, ZERO loading spinner!
    if (!state.isTranscoded || isTargetInVideoBuffer(clamped)) {
      clearTimeout(seekDebounceTimer);
      pendingSeekTarget = null;
      $('seekBlurBackdrop').onload = null;
      $('seekBlurBackdrop').classList.remove('show');
      videoEl.currentTime = state.isTranscoded ? Math.max(0, clamped - state.streamOffset) : clamped;
      return;
    }

    // 2. Outside browser RAM buffer -> show blurred keyframe preview ("blur -> sharp").
    //    Reuse already-cached hover preview in RAM (0ms, zero extra network request competing with video stream!).
    const pct = dur > 0 ? `${((clamped / dur) * 100).toFixed(2)}%` : '0%';
    $('seekbarPlayed').style.width = pct;
    $('seekbarThumb').style.left = pct;
    $('timeCur').textContent = fmtTime(clamped);
    $('timeDur').textContent = fmtTime(dur);

    const bucket = quantizedBucket(clamped, dur);
    const cacheKey = `${item.id}:${bucket}`;
    const blurEl = $('seekBlurBackdrop');
    if (previewCache.has(cacheKey)) {
      const hitUrl = previewCache.get(cacheKey);
      previewCache.delete(cacheKey);
      previewCache.set(cacheKey, hitUrl);
      blurEl.onload = null;
      blurEl.src = hitUrl;
      blurEl.classList.add('show');
      $('playerLoading').classList.remove('show');
    } else if (allowRemoteBlur) {
      // Only fetch preview backdrop during debounced keyboard seeks so clicks don't compete with the stream socket
      blurEl.onload = () => {
        if (pendingSeekTarget !== null || videoEl.readyState < 3) {
          blurEl.classList.add('show');
          $('playerLoading').classList.remove('show');
        }
      };
      blurEl.src = previewURLFor(item, bucket);
    } else {
      // Clear any stale blur backdrop or in-flight onload from an earlier debounced seek
      blurEl.onload = null;
      blurEl.classList.remove('show');
    }

    clearTimeout(seekDebounceTimer);
    if (immediate) {
      pendingSeekTarget = null;
      startStreamAt(clamped, previewCache.has(cacheKey));
    } else {
      pendingSeekTarget = clamped;
      seekDebounceTimer = setTimeout(() => {
        if (pendingSeekTarget !== null) {
          const finalTarget = pendingSeekTarget;
          pendingSeekTarget = null;
          startStreamAt(finalTarget, true);
        }
      }, debounceMs);
    }
  }

  let isHoveringWebHUD = false;
  document.querySelectorAll('.player-hud-top, .player-hud-bottom').forEach(el => {
    el.addEventListener('pointerenter', (e) => {
      if (e.pointerType !== 'mouse') return;
      isHoveringWebHUD = true;
      clearTimeout(hudTimer);
    });
    el.addEventListener('pointerleave', (e) => {
      if (e.pointerType !== 'mouse') return;
      isHoveringWebHUD = false;
      revealHUD();
    });
  });

  function syncPlayerTimelineDOM() {
    const item = state.playingItem;
    if (!item || pendingSeekTarget !== null) return;
    const dur = item.duration > 1 ? item.duration : (videoEl.duration || 0);
    const cur = effectiveCurrentTime();
    const ratio = dur > 0 ? Math.min(1, Math.max(0, cur / dur)) : 0;
    const pct = `${(ratio * 100).toFixed(2)}%`;
    $('seekbarPlayed').style.width = pct;
    $('seekbarThumb').style.left = pct;
    $('timeCur').textContent = fmtTime(cur);
    $('timeDur').textContent = fmtTime(dur);
    if (videoEl.buffered.length && dur > 0) {
      const bufEnd = (state.isTranscoded ? state.streamOffset : 0) + videoEl.buffered.end(videoEl.buffered.length - 1);
      $('seekbarBuf').style.width = `${Math.min(100, (bufEnd / dur) * 100).toFixed(2)}%`;
    }
  }

  let lastHudMouseRevealAt = 0;
  function revealHUD() {
    const stage = $('playerStage');
    const wasHidden = stage.classList.contains('hud-hidden');
    stage.classList.remove('hud-hidden');
    if (wasHidden) syncPlayerTimelineDOM();
    clearTimeout(hudTimer);
    if (!videoEl.paused) {
      hudTimer = setTimeout(() => {
        const selectFocused = document.activeElement?.matches?.('.hud-select');
        const menuOpen = $('webPlayerMenu')?.classList.contains('open');
        if (!videoEl.paused && !isHoveringWebHUD && !selectFocused && !menuOpen) {
          stage.classList.add('hud-hidden');
        }
      }, 2800);
    }
  }
  $('playerStage').addEventListener('mousemove', () => {
    const now = Date.now();
    if ($('playerStage').classList.contains('hud-hidden') || now - lastHudMouseRevealAt >= 200) {
      lastHudMouseRevealAt = now;
      revealHUD();
    }
  });

  // Touch: single tap on hidden HUD reveals HUD without pausing; double-tap left/right +/-10s.
  // Desktop: 210ms debounced single click play/pause so dblclick fullscreen never flashes pause!
  let lastTouchTapTime = 0;
  let lastTouchTapSide = '';
  let suppressNextVideoClickUntil = 0;
  let pendingVideoClickTimer = null;

  videoEl.addEventListener('touchend', (e) => {
    if (e.changedTouches.length !== 1) return;
    const now = Date.now();
    const touch = e.changedTouches[0];
    const rect = videoEl.getBoundingClientRect();
    const relX = (touch.clientX - rect.left) / Math.max(1, rect.width);
    const side = relX < 0.35 ? 'left' : (relX > 0.65 ? 'right' : 'center');
    if (now - lastTouchTapTime < 280 && side === lastTouchTapSide && (side === 'left' || side === 'right')) {
      e.preventDefault();
      clearTimeout(pendingVideoClickTimer);
      pendingVideoClickTimer = null;
      lastTouchTapTime = 0;
      suppressNextVideoClickUntil = now + 450;
      const base = pendingSeekTarget !== null ? pendingSeekTarget : effectiveCurrentTime();
      if (side === 'left') seekSmart(Math.max(0, base - 10), '快退 10 秒');
      else seekSmart(base + 10, '快进 10 秒');
      revealHUD();
      return;
    }
    lastTouchTapTime = now;
    lastTouchTapSide = side;
    if ($('playerStage').classList.contains('hud-hidden')) {
      e.preventDefault();
      suppressNextVideoClickUntil = now + 450;
      revealHUD();
    }
  }, { passive: false });

  videoEl.addEventListener('click', () => {
    if ($('webPlayerMenu')?.classList.contains('open')) {
      closeWebPlayerMenu();
      return;
    }
    if (Date.now() < suppressNextVideoClickUntil) return;
    clearTimeout(pendingVideoClickTimer);
    pendingVideoClickTimer = setTimeout(() => {
      pendingVideoClickTimer = null;
      const willPause = !videoEl.paused;
      videoEl.paused ? videoEl.play() : videoEl.pause();
      showWebOSD(willPause ? '已暂停' : '继续播放');
      revealHUD();
    }, 250);
  });
  videoEl.addEventListener('dblclick', () => {
    clearTimeout(pendingVideoClickTimer);
    pendingVideoClickTimer = null;
    $('fsBtn').click();
  });

  videoEl.addEventListener('playing', () => {
    $('autoplayGate').classList.remove('show');
    $('playerErrorGate').classList.remove('show');
    $('playerLoading').classList.remove('show');
    $('seekBlurBackdrop').onload = null;
    $('seekBlurBackdrop').classList.remove('show');
    $('playPauseBtn').innerHTML = ICON_PAUSE;
    revealHUD();
  });
  videoEl.addEventListener('error', () => {
    // Ignore intentional reset when closing the player
    if (!state.playingItem || !videoEl.getAttribute('src') || !$('playerOverlay').classList.contains('open')) return;
    const errCode = videoEl.error?.code;
    // Seamless 1-shot H.264 fallback if HEVC direct play (`hev1` on Safari) or HEVC remux fails decode/src!
    const wasUsingHEVC = !forceH264Fallback
      && browserSupportsHEVCFor(state.playingItem)
      && $('qualitySelect').value === 'original'
      && (state.playingItem.directPlayableHEVC || state.playingItem.remuxableHEVC)
      && !state.playingItem.directPlayable
      && !state.playingItem.remuxable;
    if (wasUsingHEVC && (errCode === 3 || errCode === 4)) {
      forceH264Fallback = true;
      startStreamAt(effectiveCurrentTime());
      return;
    }
    $('playerLoading').classList.remove('show');
    $('autoplayGate').classList.remove('show');
    let msg = '视频加载失败，请检查 Mac 服务或 NAS 是否在线';
    if (state.playingItem.isDownloading) {
      msg = '该视频尚未下载完成，请等待下载完毕后刷新重试';
    } else if (errCode === 2) {
      msg = '视频加载中断，请检查 Mac 服务或局域网连接';
    } else if (errCode === 3 || errCode === 4) {
      msg = '无法解析该视频文件：文件可能尚未下载完成或格式异常';
    }
    $('playerErrorMsg').textContent = msg;
    $('playerErrorGate').classList.add('show');
  });
  $('playerRetryBtn').onclick = () => {
    $('playerErrorGate').classList.remove('show');
    startStreamAt(effectiveCurrentTime());
  };
  $('playerErrBackBtn').onclick = () => closePlayer({ updateUrl: true });
  $('autoplayGate').onclick = () => {
    $('autoplayGate').classList.remove('show');
    videoEl.play().catch(() => {});
    revealHUD();
  };
  videoEl.addEventListener('waiting', () => {
    if (!$('seekBlurBackdrop').classList.contains('show')) {
      $('playerLoading').classList.add('show');
    }
  });
  videoEl.addEventListener('pause', () => {
    $('playPauseBtn').innerHTML = ICON_PLAY;
    $('playerStage').classList.remove('hud-hidden');
    syncPlayerTimelineDOM();
    clearTimeout(hudTimer);
    reportProgress(true);
  });
  videoEl.addEventListener('seeked', () => reportProgress(false));
  videoEl.addEventListener('ended', () => reportProgress(true));
  videoEl.addEventListener('timeupdate', () => {
    if ($('playerStage').classList.contains('hud-hidden')) return;
    syncPlayerTimelineDOM();
  });

  async function fetchHoverPreviewBucket(item, bucket) {
    const cacheKey = `${item.id}:${bucket}`;
    const previewEl = $('seekbarPreview');
    const imgEl = $('seekbarPreviewImg');
    if (previewCache.has(cacheKey)) {
      const hitUrl = previewCache.get(cacheKey);
      previewCache.delete(cacheKey);
      previewCache.set(cacheKey, hitUrl);
      if (activeHoverBucket === bucket) {
        displayedPreviewBucket = bucket;
        imgEl.src = hitUrl;
        imgEl.classList.add('loaded');
        previewEl.classList.remove('loading');
      }
      return;
    }
    if (previewInFlight.has(cacheKey)) return;
    previewInFlight.add(cacheKey);
    lastPreviewFetchAt = Date.now();

    try {
      const res = await fetch(previewURLFor(item, bucket), { headers: apiHeaders() });
      if (!res.ok) {
        if (activeHoverBucket === bucket) previewEl.classList.remove('loading');
        return;
      }
      const blob = await res.blob();
      if (state.playingItem !== item) return;
      const objUrl = URL.createObjectURL(blob);
      // Bounded true-LRU cap (120 frames); never revokes a blob URL currently displayed in preview/backdrop
      const MAX_PREVIEW_BLOBS = 120;
      if (previewCache.has(cacheKey)) {
        const old = previewCache.get(cacheKey);
        previewCache.delete(cacheKey);
        if (typeof old === 'string' && old.startsWith('blob:')
            && old !== $('seekbarPreviewImg')?.src && old !== $('seekBlurBackdrop')?.src) {
          URL.revokeObjectURL(old);
        }
      }
      previewCache.set(cacheKey, objUrl);
      const activePreviewSrc = $('seekbarPreviewImg')?.src || '';
      const activeBlurSrc = $('seekBlurBackdrop')?.src || '';
      for (const [k, u] of Array.from(previewCache.entries())) {
        if (previewCache.size <= MAX_PREVIEW_BLOBS) break;
        if (k === cacheKey || u === activePreviewSrc || u === activeBlurSrc) continue;
        previewCache.delete(k);
        if (typeof u === 'string' && u.startsWith('blob:')) {
          URL.revokeObjectURL(u);
        }
      }
      // Display immediately if this matches current hover OR we are actively sweeping and haven't landed on the final bucket yet
      if (activeHoverBucket === bucket || displayedPreviewBucket !== activeHoverBucket) {
        displayedPreviewBucket = bucket;
        imgEl.src = objUrl;
        imgEl.classList.add('loaded');
        if (activeHoverBucket === bucket) {
          previewEl.classList.remove('loading');
        }
      }
    } catch {
      if (activeHoverBucket === bucket) previewEl.classList.remove('loading');
    } finally {
      previewInFlight.delete(cacheKey);
    }
  }

  function updateSeekPreviewAtClientX(clientX) {
    const item = state.playingItem;
    if (!item) return null;
    const dur = item.duration > 1 ? item.duration : (videoEl.duration || 0);
    if (!dur) return null;
    const rect = $('seekbarWrap').getBoundingClientRect();
    const x = Math.min(rect.width, Math.max(0, clientX - rect.left));
    const ratio = x / rect.width;
    const hoverSec = ratio * dur;
    const halfPreview = window.innerWidth <= 540 ? 72 : 88;
    const clampedLeft = Math.max(halfPreview, Math.min(rect.width - halfPreview, x));
    const previewEl = $('seekbarPreview');
    previewEl.style.left = `${clampedLeft.toFixed(1)}px`;
    $('seekbarPreviewTimeText').textContent = fmtTime(hoverSec);

    const bucket = quantizedBucket(hoverSec, dur);
    activeHoverBucket = bucket;
    const cacheKey = `${item.id}:${bucket}`;
    const imgEl = $('seekbarPreviewImg');
    if (previewCache.has(cacheKey)) {
      const hitUrl = previewCache.get(cacheKey);
      previewCache.delete(cacheKey);
      previewCache.set(cacheKey, hitUrl);
      displayedPreviewBucket = bucket;
      imgEl.src = hitUrl;
      imgEl.classList.add('loaded');
      previewEl.classList.remove('loading');
      clearTimeout(previewDebounceTimer);
      return hoverSec;
    }

    // Mark loading immediately so stale thumbnails visibly dim + spin instead of masquerading as the new timestamp
    previewEl.classList.add('loading');

    // Fast leading + trailing throttle (100ms) backed by Mac in-process CLibAV (~30–60ms per frame)
    clearTimeout(previewDebounceTimer);
    const elapsed = Date.now() - lastPreviewFetchAt;
    if (elapsed >= 100) {
      fetchHoverPreviewBucket(item, bucket);
    } else {
      previewDebounceTimer = setTimeout(() => {
        if (state.playingItem && state.playingItem.id === item.id && activeHoverBucket === bucket) {
          fetchHoverPreviewBucket(item, bucket);
        }
      }, Math.max(40, 100 - elapsed));
    }
    return hoverSec;
  }

  $('seekbarWrap').addEventListener('mousemove', (e) => {
    if (seekCommittedClientX !== null) {
      if (Math.abs(e.clientX - seekCommittedClientX) < 4) return;
      seekCommittedClientX = null;
      $('seekbarWrap').classList.remove('seek-committed');
    }
    updateSeekPreviewAtClientX(e.clientX);
  });

  $('seekbarWrap').addEventListener('mouseleave', () => {
    clearTimeout(previewDebounceTimer);
    seekCommittedClientX = null;
    $('seekbarWrap').classList.remove('seek-committed');
    $('seekbarPreview').classList.remove('loading');
  });

  // Mobile / Touch live scrub preview + instant finger-release seek (guarded against synthetic click double-fire)
  let touchScrubSec = null;
  let suppressNextSeekClickUntil = 0;
  $('seekbarWrap').addEventListener('touchstart', (e) => {
    if (!e.touches.length) return;
    seekCommittedClientX = null;
    $('seekbarWrap').classList.remove('seek-committed');
    $('seekbarWrap').classList.add('scrubbing');
    touchScrubSec = updateSeekPreviewAtClientX(e.touches[0].clientX);
    revealHUD();
  }, { passive: true });
  $('seekbarWrap').addEventListener('touchmove', (e) => {
    if (!e.touches.length) return;
    e.preventDefault();
    touchScrubSec = updateSeekPreviewAtClientX(e.touches[0].clientX);
  }, { passive: false });
  $('seekbarWrap').addEventListener('touchend', (e) => {
    clearTimeout(previewDebounceTimer);
    $('seekbarWrap').classList.remove('scrubbing');
    $('seekbarPreview').classList.remove('loading');
    if (touchScrubSec !== null) {
      e.preventDefault();
      suppressNextSeekClickUntil = Date.now() + 450;
      const target = touchScrubSec;
      touchScrubSec = null;
      seekSmart(target, null, true);
    }
  });
  $('seekbarWrap').addEventListener('touchcancel', () => {
    clearTimeout(previewDebounceTimer);
    $('seekbarWrap').classList.remove('scrubbing');
    $('seekbarPreview').classList.remove('loading');
    touchScrubSec = null;
  });

  $('seekbarWrap').onclick = (e) => {
    if (Date.now() < suppressNextSeekClickUntil) return;
    const item = state.playingItem;
    if (!item) return;
    const dur = item.duration > 1 ? item.duration : (videoEl.duration || 0);
    if (!dur) return;
    // Immediately dismiss hover preview & its spinner on click-to-seek so only the single center loader shows
    clearTimeout(previewDebounceTimer);
    $('seekbarPreview').classList.remove('loading');
    $('seekbarWrap').classList.add('seek-committed');
    seekCommittedClientX = e.clientX;
    const rect = $('seekbarWrap').getBoundingClientRect();
    const ratio = Math.min(1, Math.max(0, (e.clientX - rect.left) / rect.width));
    // 160ms debounce on transcoded clicks coalesces rapid multi-clicks into 1 ffmpeg launch
    // (Direct Play & in-buffer seeks still execute synchronously in 0ms; allowRemoteBlur=false prevents competing preview fetch!)
    seekSmart(ratio * dur, null, !state.isTranscoded, 160, false);
  };

  $('closePlayerBtn').onclick = () => closePlayer({ updateUrl: true });
  $('playPauseBtn').onclick = () => { videoEl.paused ? videoEl.play() : videoEl.pause(); revealHUD(); };
  $('back10Btn').onclick = () => {
    const base = pendingSeekTarget !== null ? pendingSeekTarget : effectiveCurrentTime();
    seekSmart(Math.max(0, base - 10), '快退 10 秒');
    revealHUD();
  };
  $('fwd10Btn').onclick = () => {
    const base = pendingSeekTarget !== null ? pendingSeekTarget : effectiveCurrentTime();
    seekSmart(base + 10, '快进 10 秒');
    revealHUD();
  };
  $('muteBtn').onclick = () => {
    videoEl.muted = !videoEl.muted;
    $('muteBtn').innerHTML = (videoEl.muted || videoEl.volume === 0) ? ICON_MUTE : ICON_VOL;
    saveWebAudioPrefs();
  };
  $('volSlider').oninput = (e) => {
    videoEl.volume = Number(e.target.value);
    videoEl.muted = videoEl.volume === 0;
    $('muteBtn').innerHTML = videoEl.muted ? ICON_MUTE : ICON_VOL;
    saveWebAudioPrefs();
  };
  $('qualitySelect').onchange = (e) => {
    e.target.blur();
    startStreamAt(effectiveCurrentTime());
    revealHUD();
  };
  $('speedSelect').onchange = (e) => {
    e.target.blur();
    videoEl.playbackRate = Number(e.target.value) || 1;
    saveWebSpeedPref(e.target.value);
    revealHUD();
  };
  $('subtitleSelect').onchange = (e) => {
    e.target.blur();
    const v = Number(e.target.value);
    try { localStorage.setItem(WEB_PREF_SUB_OFF, v < 0 ? '1' : '0'); } catch {}
    applySelectedSubtitleTrack();
    revealHUD();
  };
  if ($('subSizeSelect')) {
    $('subSizeSelect').onchange = (e) => {
      e.target.blur();
      applyWebSubSize(e.target.value);
      revealHUD();
    };
  }
  $('fsBtn').onclick = () => {
    if (document.fullscreenElement || document.webkitFullscreenElement) {
      (document.exitFullscreen || document.webkitExitFullscreen)?.call(document);
    } else if ($('playerStage').requestFullscreen) {
      $('playerStage').requestFullscreen().catch(() => {
        if (typeof videoEl.webkitEnterFullscreen === 'function') videoEl.webkitEnterFullscreen();
      });
    } else if ($('playerStage').webkitRequestFullscreen) {
      $('playerStage').webkitRequestFullscreen();
    } else if (typeof videoEl.webkitEnterFullscreen === 'function') {
      videoEl.webkitEnterFullscreen();
    }
  };

  // Sidebar, Mobile Drawer & Bottom Nav Events
  $('mobileMenuBtn').onclick = () => {
    $('sidebar').classList.toggle('open');
    $('sidebarBackdrop').classList.toggle('open');
  };
  $('sidebarBackdrop').onclick = closeMobileDrawer;

  let searchDebounceTimer = null;
  function cancelSearchDebounce() {
    clearTimeout(searchDebounceTimer);
    searchDebounceTimer = null;
  }

  function syncSearchClearButton() {
    const btn = $('searchClearBtn');
    if (btn) btn.classList.toggle('show', ($('searchInput')?.value || '').length > 0);
  }

  document.querySelectorAll('.nav-item[data-nav]').forEach(el => {
    el.onclick = () => {
      cancelSearchDebounce();
      state.nav = el.dataset.nav;
      state.sourceId = null;
      state.sourceFolderPath = '';
      state.selectedSeries = null;
      state.search = '';
      $('searchInput').value = '';
      syncSearchClearButton();
      closeMobileDrawer();
      pushRoute(buildCurrentBrowsePath());
      updateNavHighlight();
      renderMain();
    };
  });
  $('searchInput').oninput = (e) => {
    const val = e.target.value;
    syncSearchClearButton();
    cancelSearchDebounce();
    searchDebounceTimer = setTimeout(() => {
      searchDebounceTimer = null;
      state.search = val;
      renderMain();
    }, 150);
  };
  $('searchInput').addEventListener('keydown', (e) => {
    if (e.key === 'Escape') {
      if ($('searchInput').value) {
        e.preventDefault();
        cancelSearchDebounce();
        $('searchInput').value = '';
        state.search = '';
        syncSearchClearButton();
        renderMain();
      } else {
        $('searchInput').blur();
      }
    }
  });
  $('searchClearBtn').onclick = () => {
    cancelSearchDebounce();
    $('searchInput').value = '';
    state.search = '';
    syncSearchClearButton();
    renderMain();
    $('searchInput').focus();
  };
  $('scrapeBtn').onclick = () => triggerScrape(null, false);
  $('refreshBtn').onclick = async () => {
    const epoch = spaceEpoch;
    try {
      const endpoint = state.isPrivate ? '/api/private/scan' : '/api/scan';
      const res = await fetch(endpoint, { method: 'POST', headers: apiHeaders() });
      if (epoch !== spaceEpoch) return;
      if (!res.ok) throw new Error();
      showToast('已开始刷新媒体库');
      refreshConsole(true, true);
      scheduleLibraryRefresh(epoch, 800, true);
    } catch {
      if (epoch !== spaceEpoch) return;
      showToast('刷新失败，请检查 Mac 连接', true);
    }
  };

  // --- Web Private Space PIN Modal & Lock/Unlock ---
  const pinState = {
    open: false,
    mode: 'unlock', // 'unlock' | 'setup'
    step: 0,
    firstPin: '',
    digits: '',
    busy: false,
    cooldown: 0,
    timer: null
  };

  function renderPinUI() {
    const boxes = $('pinDots').querySelectorAll('.pin-box');
    boxes.forEach((b, i) => b.classList.toggle('filled', i < pinState.digits.length));
    const disabled = pinState.busy || pinState.cooldown > 0;
    $('pinPad').querySelectorAll('button').forEach(btn => { btn.disabled = disabled; });
  }

  function setPinMessage(text, isError = false) {
    $('pinMsg').textContent = text;
    $('pinMsg').classList.toggle('muted', !isError);
  }

  function shakePinCard() {
    const card = $('pinCard');
    card.classList.remove('pin-shake');
    void card.offsetWidth;
    card.classList.add('pin-shake');
  }

  function startPinCooldown(secs) {
    clearInterval(pinState.timer);
    pinState.cooldown = secs;
    pinState.digits = '';
    setPinMessage(`尝试次数过多，请等待 ${secs} 秒后再试`, true);
    renderPinUI();
    pinState.timer = setInterval(() => {
      pinState.cooldown -= 1;
      if (pinState.cooldown <= 0) {
        clearInterval(pinState.timer);
        pinState.cooldown = 0;
        setPinMessage('', false);
      } else {
        setPinMessage(`请等待 ${pinState.cooldown} 秒后重试`, true);
      }
      renderPinUI();
    }, 1000);
  }

  async function openPinModal() {
    pinState.digits = '';
    pinState.firstPin = '';
    pinState.step = 0;
    pinState.busy = false;
    clearInterval(pinState.timer);
    pinState.cooldown = 0;
    try {
      const res = await fetch('/api/private/status');
      const st = await res.json();
      pinState.mode = st.configured ? 'unlock' : 'setup';
      $('pinTitle').textContent = st.configured ? '解锁隐私空间' : '启用隐私空间';
      $('pinSub').textContent = st.configured ? '输入 4 位密码' : '设置 4 位数字密码';
      if (st.cooldownSeconds > 0) {
        startPinCooldown(st.cooldownSeconds);
      } else {
        setPinMessage('', false);
      }
    } catch {
      pinState.mode = 'unlock';
      setPinMessage('', false);
    }
    pinState.open = true;
    $('pinModal').classList.add('open');
    renderPinUI();
  }

  function closePinModal() {
    pinState.open = false;
    pinState.digits = '';
    clearInterval(pinState.timer);
    $('pinModal').classList.remove('open');
  }

  function appendPinDigit(d) {
    if (!pinState.open || pinState.busy || pinState.cooldown > 0 || pinState.digits.length >= 4) return;
    pinState.digits += d;
    renderPinUI();
    if (pinState.digits.length === 4) {
      const entered = pinState.digits;
      setTimeout(() => submitPin(entered), 80);
    }
  }

  async function submitPin(entered) {
    if (pinState.mode === 'setup') {
      if (pinState.step === 0) {
        pinState.firstPin = entered;
        pinState.digits = '';
        pinState.step = 1;
        $('pinTitle').textContent = '确认密码';
        $('pinSub').textContent = '再次输入以确认';
        renderPinUI();
        return;
      }
      if (entered !== pinState.firstPin) {
        pinState.firstPin = '';
        pinState.step = 0;
        pinState.digits = '';
        $('pinTitle').textContent = '启用隐私空间';
        setPinMessage('两次输入的密码不一致，请重新设置', true);
        shakePinCard();
        renderPinUI();
        return;
      }
    }

    pinState.busy = true;
    setPinMessage('正在校验密钥...', false);
    renderPinUI();
    try {
      const endpoint = pinState.mode === 'setup' ? '/api/private/setup' : '/api/private/unlock';
      const res = await fetch(endpoint, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ pin: entered })
      });
      const data = await res.json().catch(() => ({}));
      pinState.busy = false;
      if (res.ok && data.token) {
        beginSpaceChange();
        state.privateToken = data.token;
        state.isPrivate = true;
        sessionStorage.setItem(PRIVATE_TOKEN_KEY, data.token);
        state.nav = 'home';
        state.sourceId = null;
        state.selectedSeries = null;
        state.search = '';
        $('searchInput').value = '';
        syncSearchClearButton();
        closePinModal();
        const targetPrivPath = state.pendingPrivatePath || '/private';
        state.pendingPrivatePath = null;
        pushRoute(targetPrivPath, false);
        await loadAll(true);
        updateNavHighlight();
      } else if (data.cooldownSeconds > 0) {
        shakePinCard();
        startPinCooldown(data.cooldownSeconds);
      } else {
        pinState.digits = '';
        setPinMessage(data.error || '密码错误', true);
        shakePinCard();
        renderPinUI();
      }
    } catch {
      pinState.busy = false;
      pinState.digits = '';
      setPinMessage('连接服务失败，请重试', true);
      renderPinUI();
    }
  }

  function beginSpaceChange() {
    spaceEpoch++;
    closeCastDialog();
    updateWebCastPill('', '');
    $('playerCastBtn').style.display = 'none';
    closeConsolePopover();
    clearInterval(consolePollTimer);
    consolePollTimer = null;
    $('consoleBtn').classList.remove('busy');
    $('consoleBtnLabel').textContent = '';
    $('consoleTaskList').replaceChildren();
    $('addSourceModal').classList.remove('open');
    addSrcState.busy = false;
    addSrcState.editingSourceId = null;
  }

  function clearPrivateView() {
    beginSpaceChange();
    state.playingItem = null;
    closePlayer({ updateUrl: false, reloadLibrary: false });
    state.currentSubtitles = [];
    videoEl.querySelectorAll('track').forEach(track => track.remove());
    $('subtitleSelect').replaceChildren();
    $('nextEpBtn').onclick = null;
    clearTimeout(toastTimer);
    $('toastBar').classList.remove('show');
    closeMobileDrawer();
    cancelSearchDebounce();
    closePhotoLightbox();
    closeInfoModal();
    closeDeleteModal(true);
    closeCardMenu();
    closeFolderMenu();
    closeSourceMenu();
    disposeLists();
    state.lib = null;
    $('content').replaceChildren();
    $('sourceNavList').replaceChildren();
    renderedView = null;
    for (const id of ['mobileNav', 'infoTitle', 'infoSub', 'infoGrid', 'lightboxTitle', 'lightboxCounter',
      'delFileList', 'delTitle', 'delSummary', 'delErrorBox', 'consoleTaskList', 'consoleBtnLabel', 'toastBar', 'asError', 'asPreviewText']) {
      $(id)?.replaceChildren();
    }
    $('pageTitle').textContent = '首页';
    $('addSourceModal').querySelectorAll('input:not([type="checkbox"])').forEach(input => { input.value = ''; });
    state.privateToken = '';
    state.isPrivate = false;
    sessionStorage.removeItem(PRIVATE_TOKEN_KEY);
    state.nav = 'home';
    state.sourceId = null;
    state.sourceFolderPath = '';
    state.selectedSeries = null;
    state.search = '';
    $('searchInput').value = '';
    syncSearchClearButton();
    state.pendingPrivatePath = null;
    state.selectedSeason = 1;
    pushRoute('/', true);
    updateSpaceChrome();
    updateNavHighlight();
  }

  async function lockPrivateSpace() {
    if (!state.isPrivate) return;
    const tok = state.privateToken;
    clearPrivateView();
    fetch('/api/private/lock', {
      method: 'POST',
      headers: tok ? { 'X-Lumina-Private-Token': tok } : {}
    }).catch(() => {});

    await loadAll(false);
  }

  $('privateKeyBtn').onclick = openPinModal;
  $('privateLockBtn').onclick = lockPrivateSpace;
  $('pinCloseBtn').onclick = closePinModal;
  $('pinModal').onclick = (e) => { if (e.target === $('pinModal')) closePinModal(); };
  $('addSourceModal')?.addEventListener('keydown', (e) => {
    if (e.key === 'Enter' && e.target?.tagName === 'INPUT' && e.target.type !== 'checkbox') {
      e.preventDefault();
      $('asSubmitBtn')?.click();
    }
  });
  $('pinPad').querySelectorAll('[data-digit]').forEach(btn => {
    btn.onclick = () => appendPinDigit(btn.dataset.digit);
  });
  $('pinBackspaceBtn').onclick = () => {
    if (!pinState.busy && pinState.digits.length) {
      pinState.digits = pinState.digits.slice(0, -1);
      renderPinUI();
    }
  };
  $('clearPrivProgressBtn').onclick = async () => {
    const epoch = spaceEpoch;
    const label = state.isPrivate ? '隐私空间' : '当前媒体库';
    if (!confirm(`确定清理${label}的全部观看进度？`)) return;
    try {
      const endpoint = state.isPrivate ? '/api/private/clear-progress' : '/api/clear-progress';
      const res = await fetch(endpoint, { method: 'POST', headers: apiHeaders() });
      if (epoch !== spaceEpoch) return;
      if (!res.ok) throw new Error();
      showToast('观看进度已清理');
      await loadAll(false);
    } catch {
      if (epoch !== spaceEpoch) return;
      showToast('清理失败，请重试', true);
    }
  };

  window.addEventListener('keydown', (e) => {
    if ($('castDialog').open) return;
    if (pinState.open) {
      if (e.key === 'Escape') { closePinModal(); return; }
      if (e.key === 'Backspace') { $('pinBackspaceBtn').click(); return; }
      if (/^[0-9]$/.test(e.key)) { appendPinDigit(e.key); return; }
      return;
    }
    if ((e.metaKey || e.ctrlKey) && e.shiftKey && e.key.toLowerCase() === 'l' && state.isPrivate) {
      e.preventDefault();
      lockPrivateSpace();
      return;
    }
    if (e.key === 'Escape') {
      if ($('deleteMediaModal')?.classList.contains('open')) { closeDeleteModal(); return; }
      if ($('addSourceModal')?.classList.contains('open')) { closeAddSourceModal(); return; }
      if ($('infoModal')?.classList.contains('open')) { closeInfoModal(); return; }
      if ($('cardMenu')?.classList.contains('open')) { closeCardMenu(); return; }
      if ($('folderMenu')?.classList.contains('open')) { closeFolderMenu(); return; }
      if ($('sourceMenu')?.classList.contains('open')) { closeSourceMenu(); return; }
      if (consoleOpen) { closeConsolePopover(); return; }
      if ($('lightbox')?.classList.contains('open')) {
        closePhotoLightbox();
        return;
      }
      if ($('playerOverlay').classList.contains('open')) {
        if ($('webPlayerMenu')?.classList.contains('open')) { closeWebPlayerMenu(); return; }
        if (webStatsOpen) { setWebStatsOpen(false); return; }
        closePlayer({ updateUrl: true });
        return;
      }
      return;
    }
    const tag = (document.activeElement?.tagName || '').toUpperCase();
    if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT') return;
    if ($('lightbox')?.classList.contains('open')) {
      if (e.key === 'ArrowLeft') { e.preventDefault(); stepPhotoLightbox(-1); return; }
      if (e.key === 'ArrowRight') { e.preventDefault(); stepPhotoLightbox(1); return; }
      return;
    }
    if (!$('playerOverlay').classList.contains('open')) return;
    if (e.code === 'Space') { e.preventDefault(); $('playPauseBtn').click(); }
    else if (e.code === 'ArrowLeft') $('back10Btn').click();
    else if (e.code === 'ArrowRight') $('fwd10Btn').click();
    else if (e.code === 'ArrowUp') {
      e.preventDefault();
      videoEl.muted = false;
      videoEl.volume = Math.min(1, Number((videoEl.volume + 0.1).toFixed(2)));
      $('volSlider').value = String(videoEl.volume);
      $('muteBtn').innerHTML = ICON_VOL;
      saveWebAudioPrefs();
      showWebOSD(`音量 ${Math.round(videoEl.volume * 100)}%`);
    } else if (e.code === 'ArrowDown') {
      e.preventDefault();
      videoEl.volume = Math.max(0, Number((videoEl.volume - 0.1).toFixed(2)));
      videoEl.muted = videoEl.volume === 0;
      $('volSlider').value = String(videoEl.volume);
      $('muteBtn').innerHTML = videoEl.muted ? ICON_MUTE : ICON_VOL;
      saveWebAudioPrefs();
      showWebOSD(videoEl.muted ? '已静音' : `音量 ${Math.round(videoEl.volume * 100)}%`);
    } else if (e.key === 'f' || e.key === 'F') $('fsBtn').click();
    else if (e.key === 'm' || e.key === 'M') $('muteBtn').click();
    else if ((e.key === 'i' || e.key === 'I') && !e.metaKey && !e.ctrlKey && !e.altKey) {
      e.preventDefault();
      setWebStatsOpen(!webStatsOpen);
    }
  });

  window.addEventListener('popstate', () => {
    applyRouteFromLocation(true);
  });

  loadWebPlayerPrefs();
  loadAll(true);
})();
