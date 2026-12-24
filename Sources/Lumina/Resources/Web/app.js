(() => {
  const PRIVATE_TOKEN_KEY = 'lumina.web.private.token';

  const state = {
    info: null,
    lib: null,
    isPrivate: false,
    privateToken: sessionStorage.getItem(PRIVATE_TOKEN_KEY) || '',
    nav: 'home',
    sourceId: null,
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
    if (state.nav === 'movies') return `${p}/movies`;
    if (state.nav === 'shows') return `${p}/shows`;
    if (state.nav === 'homeMedia') return `${p}/home-media`;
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
    if (segs[0] === 'movies') {
      state.nav = 'movies';
    } else if (segs[0] === 'shows') {
      state.nav = 'shows';
    } else if (segs[0] === 'home-media') {
      state.nav = 'homeMedia';
    } else if (segs[0] === 'library' && segs[1]) {
      state.nav = 'source';
      state.sourceId = segs[1];
    } else if (segs[0] === 'series' && segs[1]) {
      const series = (state.lib.series || []).find(g => g.id === segs[1]);
      if (series) {
        state.nav = 'shows';
        state.selectedSeries = series.id;
        const sParam = Number(params.get('s'));
        state.selectedSeason = (sParam && series.seasons.includes(sParam)) ? sParam : (series.seasons?.[0] || 1);
      } else {
        state.nav = 'shows';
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
    if (state.info) {
      $('serverHostSub').textContent = state.isPrivate
        ? '隐私空间'
        : (state.info.hostName || '');
    }
  }

  async function loadAll(applyRoute = false) {
    try {
      const infoRes = await fetch('/api/info');
      if (!infoRes.ok) throw new Error(`HTTP ${infoRes.status}`);
      state.info = await infoRes.json();

      // Re-validate sessionStorage private token on refresh (closing browser/tab clears sessionStorage!)
      if (state.privateToken && state.info.webPrivateEnabled !== false) {
        const libRes = await fetch('/api/private/library', { headers: { 'X-Lumina-Private-Token': state.privateToken } });
        if (libRes.ok) {
          state.isPrivate = true;
          state.lib = await libRes.json();
        } else {
          state.privateToken = '';
          state.isPrivate = false;
          sessionStorage.removeItem(PRIVATE_TOKEN_KEY);
        }
      }

      if (!state.isPrivate) {
        const libRes = await fetch('/api/library');
        if (!libRes.ok) throw new Error(`HTTP ${libRes.status}`);
        state.lib = await libRes.json();
      }

      updateSpaceChrome();
      $('countMovies').textContent = (state.lib.movies || []).length;
      $('countShows').textContent = (state.lib.series || []).length;
      $('countHomeMedia').textContent = (state.lib.homeMedia || []).length;
      renderSourceSidebar();
      if (applyRoute) {
        applyRouteFromLocation(false);
      } else {
        renderMain();
        syncDocumentTitle();
      }
    } catch {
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
    el.innerHTML = (state.lib.sources || []).map(s => `
      <div class="nav-item ${state.nav === 'source' && state.sourceId === s.id ? 'active' : ''}" data-source-id="${s.id}">
        <svg viewBox="0 0 24 24" fill="currentColor"><path d="M2 20h20v-4H2v4zm2-3h2v2H4v-2zM2 4v4h20V4H2zm4 3H4V5h2v2zm-4 7h20v-4H2v4zm2-3h2v2H4v-2z"/></svg>
        <span style="overflow:hidden;text-overflow:ellipsis;white-space:nowrap;">${esc(s.name)}</span>
        <span class="nav-meta">${esc(s.kind)}</span>
      </div>
    `).join('');
    el.querySelectorAll('[data-source-id]').forEach(node => {
      node.onclick = () => {
        state.nav = 'source';
        state.sourceId = node.dataset.sourceId;
        state.selectedSeries = null;
        state.search = '';
        $('searchInput').value = '';
        closeMobileDrawer();
        pushRoute(buildCurrentBrowsePath());
        updateNavHighlight();
        renderMain();
      };
    });
  }

  function updateNavHighlight() {
    document.querySelectorAll('.nav-item[data-nav], .mobile-nav-item[data-nav]').forEach(n => {
      n.classList.toggle('active', n.dataset.nav === state.nav);
    });
    renderSourceSidebar();
  }

  function mediaCardHTML(item) {
    const badges = [];
    if (item.resolutionBadge) badges.push(`<span class="pill ${item.resolutionBadge === '4K' ? 'accent' : ''}">${esc(item.resolutionBadge)}</span>`);
    if (item.hdrType) badges.push(`<span class="pill accent">${esc(item.hdrType)}</span>`);
    const progress = item.isInProgress ? `<div class="progress-track"><div class="progress-fill" style="width:${Math.max(4, Math.round(item.progress * 100))}%"></div></div>` : '';
    const ep = item.episodeCode ? `<span class="dur-pill">${esc(item.episodeCode)}</span>` : '<span></span>';
    const dur = item.formattedDuration ? `<span class="dur-pill">${esc(item.formattedDuration)}</span>` : '';
    const subParts = [item.year, item.secondaryTitle || item.videoCodec].filter(Boolean);
    return `
      <div class="card" data-play-id="${item.id}" data-kind="${item.mediaKind}">
        <div class="card-thumb">
          ${item.thumbUrl ? `<img src="${item.thumbUrl}" loading="lazy" alt="" />` : ''}
          <div class="card-vignette"></div>
          <div class="card-top"><div>${badges.join(' ')}</div></div>
          <div class="play-hover"><div class="play-circle"><svg viewBox="0 0 24 24"><path d="M8 5v14l11-7z"/></svg></div></div>
          <div class="card-bottom" style="bottom:${item.isInProgress ? '12px' : '9px'}">${ep}${dur}</div>
          ${progress}
        </div>
        <div class="card-title">${esc(item.title)}</div>
        <div class="card-sub">${esc(subParts.join(' · ') || item.formattedFileSize)}</div>
      </div>
    `;
  }

  function seriesCardHTML(series) {
    const res = series.resolutionBadge ? `<span class="pill ${series.resolutionBadge === '4K' ? 'accent' : ''}">${esc(series.resolutionBadge)}</span>` : '<span></span>';
    return `
      <div class="card" data-series-id="${esc(series.id)}">
        <div class="card-thumb">
          ${series.thumbUrl ? `<img src="${series.thumbUrl}" loading="lazy" alt="" />` : ''}
          <div class="card-vignette"></div>
          <div class="card-top">${res}<span class="dur-pill">${esc(series.episodeCountText)}</span></div>
        </div>
        <div class="card-title">${esc(series.title)}</div>
        <div class="card-sub">${esc([series.year, series.secondaryTitle || '剧集'].filter(Boolean).join(' · '))}</div>
      </div>
    `;
  }

  function renderMain() {
    const container = $('content');
    const lib = state.lib;
    if (!lib) return;

    if (state.search.trim()) {
      const q = state.search.trim().toLowerCase();
      const matched = (lib.allItems || []).filter(i =>
        (i.title || '').toLowerCase().includes(q) ||
        (i.secondaryTitle || '').toLowerCase().includes(q) ||
        (i.seriesName || '').toLowerCase().includes(q)
      );
      $('pageTitle').textContent = `搜索结果 (${matched.length})`;
      container.innerHTML = matched.length
        ? `<div class="grid">${matched.map(mediaCardHTML).join('')}</div>`
        : `<div class="empty">未找到匹配「${esc(state.search)}」的内容</div>`;
      bindCards(container);
      return;
    }

    if (state.selectedSeries) {
      const s = (lib.series || []).find(g => g.id === state.selectedSeries);
      if (s) {
        $('pageTitle').innerHTML = `<button class="back-btn" id="backSeriesBtn">← 返回</button><span>${esc(s.title)}</span>`;
        $('backSeriesBtn').onclick = () => {
          state.selectedSeries = null;
          pushRoute(buildCurrentBrowsePath());
          renderMain();
        };
        const eps = s.episodes.filter(e => (e.seasonNumber || 1) === state.selectedSeason);
        const nextEp = s.episodes.find(e => e.id === s.nextUpId) || s.episodes[0];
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
              ${nextEp ? `<div class="btn-row"><button class="btn-primary" data-play-id="${nextEp.id}">▶ ${nextEp.isInProgress ? '继续播放' : '立即播放'} ${esc(nextEp.episodeCode || '')}</button></div>` : ''}
            </div>
          </div>
          ${s.seasons.length > 1 ? `<div class="season-tabs">${s.seasons.map(sn => `<button class="season-tab ${sn === state.selectedSeason ? 'active' : ''}" data-season="${sn}">第 ${sn} 季</button>`).join('')}</div>` : ''}
          <div class="section">
            <div class="section-head"><h2>第 ${state.selectedSeason} 季</h2><span class="section-count">共 ${eps.length} 集</span></div>
            <div class="grid">${eps.map(mediaCardHTML).join('')}</div>
          </div>
        `;
        container.querySelectorAll('[data-season]').forEach(btn => {
          btn.onclick = () => {
            state.selectedSeason = Number(btn.dataset.season);
            pushRoute(buildCurrentBrowsePath(), true);
            renderMain();
          };
        });
        bindCards(container);
        return;
      }
    }

    if (state.nav === 'home') {
      $('pageTitle').textContent = '首页';
      let html = '';
      if (lib.hero) {
        const h = lib.hero;
        html += `
          <div class="hero">
            ${h.thumbUrl ? `<img src="${h.thumbUrl}" alt="" />` : ''}
            <div class="hero-grad"></div>
            <div class="hero-body">
              <div class="badges">
                ${h.isInProgress ? `<span class="pill cyan">继续观看 · ${Math.round(h.progress * 100)}%</span>` : ''}
                ${(h.technicalBadges || []).map(b => `<span class="pill ${b==='4K'||b==='HDR10'||b==='DV'?'accent':''}">${esc(b)}</span>`).join('')}
              </div>
              <div class="hero-title">${esc(h.title)}</div>
              <div class="hero-sub">${esc([h.secondaryTitle, h.year, h.formattedDuration, h.formattedFileSize].filter(Boolean).join(' · '))}</div>
              <div class="btn-row">
                <button class="btn-primary" data-play-id="${h.id}">▶ ${h.isInProgress ? '继续播放' : '立即播放'}</button>
                ${h.isInProgress ? `<button class="btn-secondary" data-play-id="${h.id}" data-from-zero="1">从头播放</button>` : ''}
              </div>
            </div>
          </div>
        `;
      }
      if (lib.continueWatching?.length) {
        html += `<div class="section"><div class="section-head"><h2>继续观看</h2><span class="section-count">${lib.continueWatching.length}</span></div><div class="shelf">${lib.continueWatching.map(mediaCardHTML).join('')}</div></div>`;
      }
      if (lib.series?.length) {
        html += `<div class="section"><div class="section-head"><h2>剧集</h2><span class="section-count">${lib.series.length}</span></div><div class="shelf">${lib.series.map(seriesCardHTML).join('')}</div></div>`;
      }
      if (lib.movies?.length) {
        html += `<div class="section"><div class="section-head"><h2>电影</h2><span class="section-count">${lib.movies.length}</span></div><div class="shelf">${lib.movies.map(mediaCardHTML).join('')}</div></div>`;
      }
      if (lib.recentlyAdded?.length) {
        html += `<div class="section"><div class="section-head"><h2>最近添加</h2><span class="section-count">${lib.recentlyAdded.length}</span></div><div class="shelf">${lib.recentlyAdded.map(mediaCardHTML).join('')}</div></div>`;
      }
      container.innerHTML = html || (state.isPrivate
        ? `<div class="empty">隐私空间暂无内容</div>`
        : `<div class="empty">暂无媒体内容</div>`);
      bindCards(container);
    } else if (state.nav === 'movies') {
      $('pageTitle').textContent = '电影';
      const list = lib.movies || [];
      container.innerHTML = list.length ? `<div class="grid">${list.map(mediaCardHTML).join('')}</div>` : `<div class="empty">暂无电影</div>`;
      bindCards(container);
    } else if (state.nav === 'shows') {
      $('pageTitle').textContent = '剧集';
      const list = lib.series || [];
      container.innerHTML = list.length ? `<div class="grid">${list.map(seriesCardHTML).join('')}</div>` : `<div class="empty">暂无剧集</div>`;
      bindCards(container);
    } else if (state.nav === 'homeMedia') {
      $('pageTitle').textContent = '家庭视频与照片';
      const list = lib.homeMedia || [];
      container.innerHTML = list.length ? `<div class="grid">${list.map(mediaCardHTML).join('')}</div>` : `<div class="empty">暂无家庭视频或照片</div>`;
      bindCards(container);
    } else if (state.nav === 'source') {
      const src = (lib.sources || []).find(s => s.id === state.sourceId);
      $('pageTitle').textContent = src ? `${src.name} (${src.kind})` : '媒体库';
      const list = (lib.allItems || []).filter(i => i.sourceId === state.sourceId);
      container.innerHTML = list.length ? `<div class="grid">${list.map(mediaCardHTML).join('')}</div>` : `<div class="empty">该媒体库为空</div>`;
      bindCards(container);
    }
  }

  function bindCards(root) {
    root.querySelectorAll('[data-play-id]').forEach(el => {
      el.onclick = () => {
        const id = el.dataset.playId;
        const fromZero = el.dataset.fromZero === '1';
        const item = (state.lib.allItems || []).find(i => i.id === id);
        if (!item) return;
        if (item.mediaKind === 'photo') {
          openPhotoLightbox(item);
        } else {
          openPlayer(item, fromZero);
        }
      };
    });
    root.querySelectorAll('[data-series-id]').forEach(el => {
      el.onclick = () => {
        const sid = el.dataset.seriesId;
        const s = (state.lib.series || []).find(g => g.id === sid);
        state.selectedSeries = sid;
        state.selectedSeason = s?.seasons?.[0] || 1;
        pushRoute(buildCurrentBrowsePath());
        renderMain();
      };
    });
  }

  // --- Photo Lightbox ---
  function openPhotoLightbox(item) {
    $('lightboxTitle').textContent = item.title;
    const img = $('lightboxImg');
    img.onerror = () => showToast('照片加载失败', true);
    img.src = state.isPrivate
      ? `/api/private/photo/${item.id}?pt=${encodeURIComponent(state.privateToken)}`
      : `/api/photo/${item.id}`;
    $('lightbox').classList.add('open');
  }
  $('closeLightboxBtn').onclick = () => {
    $('lightbox').classList.remove('open');
    $('lightboxImg').src = '';
  };

  // --- Web Player ---
  function findNextEpisode(item) {
    if (item.mediaKind !== 'episode' || !item.seriesKey) return null;
    const s = (state.lib.series || []).find(g => g.id === item.seriesKey);
    if (!s) return null;
    const idx = s.episodes.findIndex(e => e.id === item.id);
    return (idx >= 0 && idx + 1 < s.episodes.length) ? s.episodes[idx + 1] : null;
  }

  async function openPlayer(item, fromZero = false, opts = {}) {
    const updateUrl = opts.updateUrl !== false;
    const replaceUrl = opts.replaceUrl === true;
    state.playingItem = item;
    if (updateUrl) {
      pushRoute(buildWatchPath(item.id), replaceUrl);
    } else {
      syncDocumentTitle();
    }

    // Reset hover preview state for the newly opened item
    activeHoverBucket = -1;
    displayedPreviewBucket = -1;
    $('seekbarPreview').classList.remove('loading');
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
    $('nextEpBtn').onclick = () => nextEp && openPlayer(nextEp, false, { updateUrl: true, replaceUrl: false });

    $('qualitySelect').value = 'original';
    const startAt = (opts.explicitStartSec !== null && opts.explicitStartSec !== undefined)
      ? Math.max(0, Math.floor(opts.explicitStartSec))
      : ((!fromZero && item.isInProgress) ? Math.floor(item.playbackPosition) : 0);

    // Fetch available subtitles asynchronously
    $('subtitleSelect').innerHTML = '<option value="-1">字幕：关闭</option>';
    state.currentSubtitles = [];
    const subListUrl = state.isPrivate ? `/api/private/subtitles/${item.id}` : `/api/subtitles/${item.id}`;
    fetch(subListUrl, { headers: apiHeaders() }).then(r => r.json()).then(d => {
      state.currentSubtitles = d.subtitles || [];
      if (state.currentSubtitles.length) {
        $('subtitleSelect').innerHTML = '<option value="-1">字幕：关闭</option>' +
          state.currentSubtitles.map(s => `<option value="${s.index}">${esc(s.label)}</option>`).join('');
      }
    }).catch(() => {});

    startStreamAt(startAt);
    clearInterval(state.progressTimer);
    state.progressTimer = setInterval(reportProgress, 5000);
  }

  function startStreamAt(seconds, silentLoading = false) {
    const item = state.playingItem;
    if (!item) return;
    const q = $('qualitySelect').value;
    const useDirect = (q === 'original' && item.directPlayable);
    const useRemux = (q === 'original' && !useDirect && item.remuxable);
    state.isTranscoded = !useDirect;
    state.streamOffset = useDirect ? 0 : Math.max(0, seconds);

    if (!silentLoading || !$('seekBlurBackdrop').classList.contains('show')) {
      $('playerLoadingText').textContent = '正在加载...';
      $('playerLoading').classList.add('show');
    }

    // Remove existing text tracks
    videoEl.querySelectorAll('track').forEach(t => t.remove());

    const ptQuery = state.isPrivate ? `&pt=${encodeURIComponent(state.privateToken)}` : '';
    const apiPrefix = state.isPrivate ? '/api/private' : '/api';
    if (useDirect) {
      videoEl.src = state.isPrivate
        ? `${apiPrefix}/direct/${item.id}.mp4?pt=${encodeURIComponent(state.privateToken)}`
        : `${apiPrefix}/direct/${item.id}.mp4`;
      videoEl.currentTime = Math.max(0, seconds);
    } else {
      videoEl.src = `${apiPrefix}/transcode/${item.id}.mp4?ss=${state.streamOffset.toFixed(1)}&q=${encodeURIComponent(q)}${ptQuery}`;
    }
    videoEl.playbackRate = Number($('speedSelect').value) || 1;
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

  function reportProgress() {
    const item = state.playingItem;
    if (!item || videoEl.paused) return;
    const pos = effectiveCurrentTime();
    if (pos < 2) return;
    const url = state.isPrivate ? `/api/private/items/${item.id}/progress` : `/api/items/${item.id}/progress`;
    fetch(url, {
      method: 'POST',
      headers: apiHeaders({ 'Content-Type': 'application/json' }),
      body: JSON.stringify({ position: pos, duration: item.duration || videoEl.duration || 0 })
    }).catch(() => {});
  }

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
    reportProgress();
    clearInterval(state.progressTimer);
    clearTimeout(seekDebounceTimer);
    clearTimeout(previewDebounceTimer);
    pendingSeekTarget = null;
    clearPreviewObjectURLs();
    $('autoplayGate').classList.remove('show');
    $('playerErrorGate').classList.remove('show');
    $('seekBlurBackdrop').classList.remove('show');
    $('seekBlurBackdrop').removeAttribute('src');
    $('seekbarPreview').classList.remove('loading');
    $('seekbarPreviewImg').classList.remove('loaded');
    $('seekbarPreviewImg').removeAttribute('src');
    videoEl.pause();
    videoEl.removeAttribute('src');
    videoEl.load();
    $('playerOverlay').classList.remove('open');
    state.playingItem = null;

    if (updateUrl) {
      if (state.hasInternalBack && window.location.pathname.includes('/watch/')) {
        history.back();
        if (reloadLibrary) setTimeout(() => loadAll(false), 120);
        return;
      }
      // Direct entry to /watch/:id -> return cleanly to parent series or home route
      if (closedItem?.mediaKind === 'episode' && closedItem.seriesKey) {
        state.nav = 'shows';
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

  function seekSmart(targetAbsSec, osdLabel) {
    const item = state.playingItem;
    if (!item) return;
    const dur = item.duration > 1 ? item.duration : (videoEl.duration || 0);
    const clamped = Math.max(0, dur > 1 ? Math.min(targetAbsSec, dur - 0.5) : targetAbsSec);

    if (osdLabel) showWebOSD(osdLabel);

    // 1. Direct Play or inside transcoded browser RAM buffer -> INSTANT 0ms seek, ZERO loading spinner!
    if (!state.isTranscoded || isTargetInVideoBuffer(clamped)) {
      clearTimeout(seekDebounceTimer);
      pendingSeekTarget = null;
      $('seekBlurBackdrop').classList.remove('show');
      videoEl.currentTime = state.isTranscoded ? Math.max(0, clamped - state.streamOffset) : clamped;
      return;
    }

    // 2. Outside browser RAM buffer -> show blurred keyframe preview immediately ("blur -> sharp")
    //    and coalesce rapid arrow-key presses so only ONE backend ffmpeg restart runs!
    pendingSeekTarget = clamped;
    const pct = dur > 0 ? `${((clamped / dur) * 100).toFixed(2)}%` : '0%';
    $('seekbarPlayed').style.width = pct;
    $('seekbarThumb').style.left = pct;
    $('timeElapsed').innerHTML = `${fmtTime(clamped)} <span class="time-muted">/ ${fmtTime(dur)}</span>`;

    const bucket = quantizedBucket(clamped, dur);
    const pUrl = previewURLFor(item, bucket);
    const blurEl = $('seekBlurBackdrop');
    blurEl.onload = () => {
      if (pendingSeekTarget !== null || videoEl.readyState < 3) {
        blurEl.classList.add('show');
        $('playerLoading').classList.remove('show');
      }
    };
    blurEl.src = pUrl;

    clearTimeout(seekDebounceTimer);
    seekDebounceTimer = setTimeout(() => {
      if (pendingSeekTarget !== null) {
        const finalTarget = pendingSeekTarget;
        pendingSeekTarget = null;
        startStreamAt(finalTarget, true);
      }
    }, 240);
  }

  function revealHUD() {
    $('playerStage').classList.remove('hud-hidden');
    clearTimeout(hudTimer);
    if (!videoEl.paused) {
      hudTimer = setTimeout(() => {
        if (!videoEl.paused) $('playerStage').classList.add('hud-hidden');
      }, 2800);
    }
  }
  $('playerStage').addEventListener('mousemove', revealHUD);
  videoEl.addEventListener('click', () => {
    videoEl.paused ? videoEl.play() : videoEl.pause();
    revealHUD();
  });
  videoEl.addEventListener('dblclick', () => $('fsBtn').click());

  videoEl.addEventListener('playing', () => {
    $('autoplayGate').classList.remove('show');
    $('playerErrorGate').classList.remove('show');
    $('playerLoading').classList.remove('show');
    $('seekBlurBackdrop').classList.remove('show');
    $('playPauseBtn').innerHTML = ICON_PAUSE;
    revealHUD();
  });
  videoEl.addEventListener('error', () => {
    // Ignore intentional reset when closing the player
    if (!state.playingItem || !videoEl.getAttribute('src') || !$('playerOverlay').classList.contains('open')) return;
    $('playerLoading').classList.remove('show');
    $('autoplayGate').classList.remove('show');
    $('playerErrorMsg').textContent = '播放中断，请检查 Mac 或网络连接';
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
    clearTimeout(hudTimer);
  });
  videoEl.addEventListener('timeupdate', () => {
    const item = state.playingItem;
    if (!item || pendingSeekTarget !== null) return;
    const dur = item.duration > 1 ? item.duration : (videoEl.duration || 0);
    const cur = effectiveCurrentTime();
    const ratio = dur > 0 ? Math.min(1, Math.max(0, cur / dur)) : 0;
    const pct = `${(ratio * 100).toFixed(2)}%`;
    $('seekbarPlayed').style.width = pct;
    $('seekbarThumb').style.left = pct;
    $('timeElapsed').innerHTML = `${fmtTime(cur)} <span class="time-muted">/ ${fmtTime(dur)}</span>`;
    if (videoEl.buffered.length && dur > 0) {
      const bufEnd = (state.isTranscoded ? state.streamOffset : 0) + videoEl.buffered.end(videoEl.buffered.length - 1);
      $('seekbarBuf').style.width = `${Math.min(100, (bufEnd / dur) * 100).toFixed(2)}%`;
    }
  });

  async function fetchHoverPreviewBucket(item, bucket) {
    const cacheKey = `${item.id}:${bucket}`;
    const previewEl = $('seekbarPreview');
    const imgEl = $('seekbarPreviewImg');
    if (previewCache.has(cacheKey)) {
      if (activeHoverBucket === bucket) {
        displayedPreviewBucket = bucket;
        imgEl.src = previewCache.get(cacheKey);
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
      if (!state.playingItem || state.playingItem.id !== item.id) return;
      const objUrl = URL.createObjectURL(blob);
      previewCache.set(cacheKey, objUrl);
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

  $('seekbarWrap').addEventListener('mousemove', (e) => {
    const item = state.playingItem;
    if (!item) return;
    const dur = item.duration > 1 ? item.duration : (videoEl.duration || 0);
    if (!dur) return;
    const rect = $('seekbarWrap').getBoundingClientRect();
    const x = Math.min(rect.width, Math.max(0, e.clientX - rect.left));
    const ratio = x / rect.width;
    const hoverSec = ratio * dur;
    const clampedLeft = Math.max(88, Math.min(rect.width - 88, x));
    const previewEl = $('seekbarPreview');
    previewEl.style.left = `${clampedLeft.toFixed(1)}px`;
    $('seekbarPreviewTimeText').textContent = fmtTime(hoverSec);

    const bucket = quantizedBucket(hoverSec, dur);
    activeHoverBucket = bucket;
    const cacheKey = `${item.id}:${bucket}`;
    const imgEl = $('seekbarPreviewImg');
    if (previewCache.has(cacheKey)) {
      displayedPreviewBucket = bucket;
      imgEl.src = previewCache.get(cacheKey);
      imgEl.classList.add('loaded');
      previewEl.classList.remove('loading');
      clearTimeout(previewDebounceTimer);
      return;
    }

    // Mark loading immediately so stale thumbnails visibly dim + spin instead of masquerading as the new timestamp
    previewEl.classList.add('loading');

    // Leading + trailing throttle (240ms): frames update live WHILE dragging instead of resetting forever!
    clearTimeout(previewDebounceTimer);
    const elapsed = Date.now() - lastPreviewFetchAt;
    if (elapsed >= 240) {
      fetchHoverPreviewBucket(item, bucket);
    } else {
      previewDebounceTimer = setTimeout(() => {
        if (state.playingItem && state.playingItem.id === item.id && activeHoverBucket === bucket) {
          fetchHoverPreviewBucket(item, bucket);
        }
      }, Math.max(80, 240 - elapsed));
    }
  });

  $('seekbarWrap').addEventListener('mouseleave', () => {
    clearTimeout(previewDebounceTimer);
    $('seekbarPreview').classList.remove('loading');
  });

  $('seekbarWrap').onclick = (e) => {
    const item = state.playingItem;
    if (!item) return;
    const dur = item.duration > 1 ? item.duration : (videoEl.duration || 0);
    if (!dur) return;
    const rect = $('seekbarWrap').getBoundingClientRect();
    const ratio = Math.min(1, Math.max(0, (e.clientX - rect.left) / rect.width));
    seekSmart(ratio * dur);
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
  };
  $('volSlider').oninput = (e) => {
    videoEl.volume = Number(e.target.value);
    videoEl.muted = videoEl.volume === 0;
    $('muteBtn').innerHTML = videoEl.muted ? ICON_MUTE : ICON_VOL;
  };
  $('qualitySelect').onchange = () => startStreamAt(effectiveCurrentTime());
  $('speedSelect').onchange = (e) => { videoEl.playbackRate = Number(e.target.value); };
  $('subtitleSelect').onchange = (e) => {
    videoEl.querySelectorAll('track').forEach(t => t.remove());
    const idx = Number(e.target.value);
    const sub = state.currentSubtitles.find(s => s.index === idx);
    if (sub) {
      const track = document.createElement('track');
      track.kind = 'subtitles';
      track.label = sub.label;
      track.src = sub.url;
      track.default = true;
      videoEl.appendChild(track);
      if (videoEl.textTracks[0]) videoEl.textTracks[0].mode = 'showing';
    }
  };
  $('fsBtn').onclick = () => {
    if (!document.fullscreenElement) $('playerStage').requestFullscreen?.();
    else document.exitFullscreen?.();
  };

  // Sidebar, Mobile Drawer & Bottom Nav Events
  $('mobileMenuBtn').onclick = () => {
    $('sidebar').classList.toggle('open');
    $('sidebarBackdrop').classList.toggle('open');
  };
  $('sidebarBackdrop').onclick = closeMobileDrawer;

  document.querySelectorAll('.nav-item[data-nav], .mobile-nav-item[data-nav]').forEach(el => {
    el.onclick = () => {
      state.nav = el.dataset.nav;
      state.sourceId = null;
      state.selectedSeries = null;
      state.search = '';
      $('searchInput').value = '';
      closeMobileDrawer();
      pushRoute(buildCurrentBrowsePath());
      updateNavHighlight();
      renderMain();
    };
  });
  $('searchInput').oninput = (e) => {
    state.search = e.target.value;
    renderMain();
  };
  $('refreshBtn').onclick = async () => {
    try {
      const res = await fetch('/api/scan', { method: 'POST' });
      if (!res.ok) throw new Error();
      showToast('已开始刷新媒体库');
      setTimeout(() => loadAll(false), 800);
    } catch {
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
      const data = await res.json();
      pinState.busy = false;
      if (res.ok && data.token) {
        state.privateToken = data.token;
        state.isPrivate = true;
        sessionStorage.setItem(PRIVATE_TOKEN_KEY, data.token);
        state.nav = 'home';
        state.sourceId = null;
        state.selectedSeries = null;
        state.search = '';
        $('searchInput').value = '';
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

  async function lockPrivateSpace() {
    if (!state.isPrivate) return;
    if ($('playerOverlay').classList.contains('open')) {
      videoEl.pause();
      videoEl.removeAttribute('src');
      videoEl.load();
      clearInterval(state.progressTimer);
      $('playerOverlay').classList.remove('open');
      state.playingItem = null;
    }
    $('lightbox').classList.remove('open');
    $('lightboxImg').src = '';

    const tok = state.privateToken;
    state.privateToken = '';
    state.isPrivate = false;
    clearPreviewObjectURLs();
    sessionStorage.removeItem(PRIVATE_TOKEN_KEY);
    state.nav = 'home';
    state.sourceId = null;
    state.selectedSeries = null;
    state.search = '';
    $('searchInput').value = '';
    pushRoute('/', true);

    fetch('/api/private/lock', {
      method: 'POST',
      headers: tok ? { 'X-Lumina-Private-Token': tok } : {}
    }).catch(() => {});

    await loadAll(false);
    updateNavHighlight();
  }

  $('privateKeyBtn').onclick = openPinModal;
  $('privateLockBtn').onclick = lockPrivateSpace;
  $('pinCloseBtn').onclick = closePinModal;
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
    const label = state.isPrivate ? '隐私空间' : '当前媒体库';
    if (!confirm(`确定清理${label}的全部观看进度？`)) return;
    try {
      const endpoint = state.isPrivate ? '/api/private/clear-progress' : '/api/clear-progress';
      const res = await fetch(endpoint, { method: 'POST', headers: apiHeaders() });
      if (!res.ok) throw new Error();
      showToast('观看进度已清理');
      await loadAll(false);
    } catch {
      showToast('清理失败，请重试', true);
    }
  };

  window.addEventListener('keydown', (e) => {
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
    if (!$('playerOverlay').classList.contains('open')) return;
    if (e.code === 'Space') { e.preventDefault(); $('playPauseBtn').click(); }
    else if (e.code === 'ArrowLeft') $('back10Btn').click();
    else if (e.code === 'ArrowRight') $('fwd10Btn').click();
    else if (e.code === 'Escape') closePlayer({ updateUrl: true });
    else if (e.key === 'f' || e.key === 'F') $('fsBtn').click();
    else if (e.key === 'm' || e.key === 'M') $('muteBtn').click();
  });

  window.addEventListener('popstate', () => {
    applyRouteFromLocation(true);
  });

  loadAll(true);
})();
