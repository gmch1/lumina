import Foundation

/// Self-contained Jellyfin-inspired dark obsidian Web UI for Lumina Remote Mode.
/// Zero external CDN dependencies — loads instantaneously over LAN on Windows, iPad, Android, and macOS browsers.
enum RemoteWebUI {
    static let indexHTML: String = #"""
<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="UTF-8" />
<meta name="viewport" content="width=device-width, initial-scale=1.0" />
<title>Lumina · 局域网影音中心</title>
<style>
  :root {
    --bg: #0b0d12;
    --bg-elev: #131722;
    --bg-card: #171c29;
    --border: rgba(255,255,255,0.10);
    --border-hover: rgba(255,255,255,0.38);
    --text: rgba(255,255,255,0.94);
    --muted: rgba(255,255,255,0.56);
    --accent: #00a4dc;
    --accent-soft: rgba(0,164,220,0.18);
    --sidebar-w: 244px;
    --radius: 14px;
  }
  * { box-sizing: border-box; margin: 0; padding: 0; }
  html, body {
    height: 100%;
    color-scheme: dark;
    background: var(--bg);
    color: var(--text);
    font-family: -apple-system, BlinkMacSystemFont, "SF Pro Display", "PingFang SC", "Segoe UI", Roboto, sans-serif;
    -webkit-font-smoothing: antialiased;
    overflow: hidden;
  }
  .app {
    display: flex;
    height: 100vh;
    width: 100vw;
    background:
      radial-gradient(ellipse 70% 45% at 60% 0%, rgba(0,164,220,0.09), transparent 70%),
      var(--bg);
  }

  /* Sidebar (Jellyfin style) */
  .sidebar {
    width: var(--sidebar-w);
    min-width: var(--sidebar-w);
    background: rgba(15, 18, 26, 0.92);
    border-right: 1px solid var(--border);
    display: flex;
    flex-direction: column;
    padding: 20px 14px;
    overflow-y: auto;
    backdrop-filter: blur(20px);
  }
  .brand {
    display: flex;
    align-items: center;
    gap: 11px;
    padding: 4px 10px 20px;
  }
  .brand-mark {
    width: 34px;
    height: 34px;
    border-radius: 10px;
    background: linear-gradient(135deg, #27c8f8, #5c6ef8);
    display: grid;
    place-items: center;
    box-shadow: 0 6px 18px rgba(39,200,248,0.28);
    flex-shrink: 0;
  }
  .brand-mark svg { width: 18px; height: 18px; fill: #fff; }
  .brand > div:last-child { min-width: 0; }
  .brand-title { font-size: 17px; font-weight: 700; letter-spacing: 0.2px; }
  .brand-sub { font-size: 11px; color: var(--muted); white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
  .nav-section {
    font-size: 11px;
    font-weight: 600;
    color: var(--muted);
    letter-spacing: 0.6px;
    padding: 14px 12px 6px;
    text-transform: uppercase;
  }
  .nav-item {
    display: flex;
    align-items: center;
    gap: 11px;
    padding: 10px 12px;
    border-radius: 10px;
    cursor: pointer;
    font-size: 14px;
    color: rgba(255,255,255,0.82);
    transition: background 0.16s, color 0.16s;
    user-select: none;
  }
  .nav-item:hover { background: rgba(255,255,255,0.07); color: #fff; }
  .nav-item.active { background: var(--accent-soft); color: #fff; font-weight: 600; }
  .nav-item svg { width: 17px; height: 17px; opacity: 0.85; flex-shrink: 0; }
  .nav-meta {
    margin-left: auto;
    font-size: 11px;
    color: var(--muted);
    background: rgba(255,255,255,0.07);
    padding: 2px 7px;
    border-radius: 99px;
  }
  .sidebar-footer {
    margin-top: auto;
    padding: 14px 10px 2px;
    border-top: 1px solid var(--border);
    font-size: 11px;
    color: var(--muted);
    line-height: 1.6;
  }
  .status-dot {
    display: inline-block;
    width: 7px;
    height: 7px;
    border-radius: 50%;
    background: #34d399;
    margin-right: 6px;
  }

  /* Main Area */
  .main {
    flex: 1;
    display: flex;
    flex-direction: column;
    overflow: hidden;
  }
  .topbar {
    height: 64px;
    display: flex;
    align-items: center;
    gap: 14px;
    padding: 0 28px;
    border-bottom: 1px solid rgba(255,255,255,0.06);
    background: rgba(11, 13, 18, 0.72);
    backdrop-filter: blur(18px);
    flex-shrink: 0;
  }
  .page-title {
    font-size: 19px;
    font-weight: 700;
    margin-right: auto;
    display: flex;
    align-items: center;
    gap: 10px;
    min-width: 0;
  }
  .page-title span {
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
  }
  .back-btn {
    background: rgba(255,255,255,0.10);
    border: 1px solid var(--border);
    color: #fff;
    padding: 6px 12px;
    border-radius: 99px;
    cursor: pointer;
    font-size: 13px;
    white-space: nowrap;
    flex-shrink: 0;
  }
  .back-btn:hover { background: rgba(255,255,255,0.18); }
  .search-box {
    display: flex;
    align-items: center;
    gap: 8px;
    background: rgba(255,255,255,0.07);
    border: 1px solid var(--border);
    border-radius: 99px;
    padding: 7px 14px;
    width: 280px;
  }
  .search-box input {
    background: none;
    border: none;
    outline: none;
    color: #fff;
    font-size: 13.5px;
    width: 100%;
  }
  .search-box input::placeholder { color: var(--muted); }
  .icon-btn {
    width: 34px;
    height: 34px;
    border-radius: 50%;
    background: rgba(255,255,255,0.08);
    border: 1px solid var(--border);
    color: #fff;
    display: grid;
    place-items: center;
    cursor: pointer;
    transition: background 0.15s;
  }
  .icon-btn:hover { background: rgba(255,255,255,0.16); }

  .content {
    flex: 1;
    overflow-y: auto;
    padding: 22px 28px 56px;
  }

  /* Hero Banner */
  .hero {
    position: relative;
    height: 340px;
    border-radius: 20px;
    overflow: hidden;
    margin-bottom: 34px;
    border: 1px solid rgba(255,255,255,0.14);
    box-shadow: 0 20px 50px rgba(0,0,0,0.5);
    background: linear-gradient(135deg, #1a2133, #0e121d);
  }
  .hero img {
    width: 100%;
    height: 100%;
    object-fit: cover;
    display: block;
  }
  .hero-grad {
    position: absolute;
    inset: 0;
    background:
      linear-gradient(to top, rgba(11,13,18,0.95) 0%, rgba(11,13,18,0.35) 55%, transparent 100%),
      linear-gradient(to right, rgba(11,13,18,0.78) 0%, transparent 62%);
  }
  .hero-body {
    position: absolute;
    left: 34px;
    bottom: 30px;
    right: 34px;
    max-width: 680px;
  }
  .badges { display: flex; flex-wrap: wrap; gap: 6px; margin-bottom: 10px; }
  .pill {
    font-size: 11px;
    font-weight: 700;
    padding: 3px 8px;
    border-radius: 6px;
    background: rgba(0,0,0,0.58);
    border: 1px solid rgba(255,255,255,0.18);
    color: #fff;
  }
  .pill.accent { background: rgba(255,255,255,0.94); color: #000; border-color: transparent; }
  .pill.cyan { background: var(--accent); color: #fff; border-color: transparent; }
  .hero-title {
    font-size: 34px;
    font-weight: 800;
    line-height: 1.15;
    margin-bottom: 6px;
    text-shadow: 0 4px 18px rgba(0,0,0,0.55);
  }
  .hero-sub { font-size: 14px; color: rgba(255,255,255,0.75); margin-bottom: 18px; }
  .btn-row { display: flex; gap: 12px; align-items: center; }
  .btn-primary {
    background: #fff;
    color: #000;
    border: none;
    border-radius: 99px;
    padding: 11px 24px;
    font-size: 14px;
    font-weight: 700;
    cursor: pointer;
    display: inline-flex;
    align-items: center;
    gap: 8px;
    transition: transform 0.14s, opacity 0.14s;
  }
  .btn-primary:hover { transform: scale(1.03); }
  .btn-secondary {
    background: rgba(255,255,255,0.14);
    color: #fff;
    border: 1px solid rgba(255,255,255,0.2);
    border-radius: 99px;
    padding: 10px 18px;
    font-size: 13.5px;
    font-weight: 600;
    cursor: pointer;
    backdrop-filter: blur(12px);
  }
  .btn-secondary:hover { background: rgba(255,255,255,0.22); }

  /* Shelves & Grids */
  .section { margin-bottom: 34px; }
  .section-head {
    display: flex;
    align-items: baseline;
    gap: 10px;
    margin-bottom: 14px;
  }
  .section-head h2 { font-size: 20px; font-weight: 700; }
  .section-count { font-size: 13px; color: var(--muted); }
  .shelf {
    display: flex;
    gap: 18px;
    overflow-x: auto;
    padding: 4px 2px 10px;
    scrollbar-width: thin;
  }
  .shelf .card { width: 278px; flex-shrink: 0; }
  .grid {
    display: grid;
    grid-template-columns: repeat(auto-fill, minmax(250px, 1fr));
    gap: 22px 18px;
  }

  /* Widescreen 16:9 Media Card */
  .card {
    cursor: pointer;
    transition: transform 0.2s ease;
  }
  .card:hover { transform: translateY(-3px); }
  .card-thumb {
    position: relative;
    aspect-ratio: 16 / 9;
    border-radius: var(--radius);
    overflow: hidden;
    background: linear-gradient(135deg, #1d2333, #111520);
    border: 1px solid var(--border);
    box-shadow: 0 8px 22px rgba(0,0,0,0.34);
  }
  .card:hover .card-thumb { border-color: var(--border-hover); box-shadow: 0 14px 32px rgba(0,0,0,0.52); }
  .card-thumb img { width: 100%; height: 100%; object-fit: cover; display: block; }
  .card-vignette {
    position: absolute;
    inset: 0;
    background: linear-gradient(to top, rgba(0,0,0,0.72) 0%, transparent 55%);
  }
  .card-top {
    position: absolute;
    top: 9px;
    left: 9px;
    right: 9px;
    display: flex;
    justify-content: space-between;
    align-items: center;
    gap: 6px;
  }
  .card-bottom {
    position: absolute;
    left: 10px;
    right: 10px;
    bottom: 9px;
    display: flex;
    justify-content: space-between;
    align-items: center;
    font-size: 11px;
    font-weight: 600;
  }
  .dur-pill {
    background: rgba(0,0,0,0.68);
    padding: 2px 7px;
    border-radius: 99px;
    font-variant-numeric: tabular-nums;
  }
  .play-hover {
    position: absolute;
    inset: 0;
    display: grid;
    place-items: center;
    opacity: 0;
    transition: opacity 0.18s;
  }
  .card:hover .play-hover { opacity: 1; }
  .play-circle {
    width: 48px;
    height: 48px;
    border-radius: 50%;
    background: rgba(0,0,0,0.56);
    border: 1px solid rgba(255,255,255,0.45);
    backdrop-filter: blur(10px);
    display: grid;
    place-items: center;
  }
  .play-circle svg { width: 20px; height: 20px; fill: #fff; margin-left: 2px; }
  .progress-track {
    position: absolute;
    left: 10px;
    right: 10px;
    bottom: 4px;
    height: 3.5px;
    border-radius: 99px;
    background: rgba(255,255,255,0.28);
    overflow: hidden;
  }
  .progress-fill { height: 100%; background: var(--accent); border-radius: 99px; }
  .card-title {
    margin-top: 8px;
    font-size: 14px;
    font-weight: 600;
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
  }
  .card-sub {
    margin-top: 2px;
    font-size: 12px;
    color: var(--muted);
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
  }

  /* Season Tabs */
  .season-tabs { display: flex; gap: 10px; margin-bottom: 20px; flex-wrap: wrap; }
  .season-tab {
    padding: 7px 16px;
    border-radius: 99px;
    background: rgba(255,255,255,0.10);
    color: rgba(255,255,255,0.85);
    border: none;
    cursor: pointer;
    font-size: 13.5px;
    font-weight: 600;
  }
  .season-tab.active { background: #fff; color: #000; }

  /* Full-Bleed Jellyfin Web Player Overlay */
  .player-overlay {
    position: fixed;
    inset: 0;
    background: #000;
    z-index: 1000;
    display: none;
    flex-direction: column;
  }
  .player-overlay.open { display: flex; }
  .player-stage {
    position: relative;
    flex: 1;
    display: grid;
    place-items: center;
    background: #000;
    overflow: hidden;
  }
  .player-stage video {
    width: 100%;
    height: 100%;
    object-fit: contain;
    background: #000;
  }
  .player-hud-top {
    position: absolute;
    top: 0; left: 0; right: 0;
    padding: 18px 22px 34px;
    background: linear-gradient(to bottom, rgba(0,0,0,0.82), transparent);
    display: flex;
    align-items: center;
    gap: 10px;
    z-index: 10;
    max-width: 100%;
    overflow: hidden;
  }
  .player-title-wrap { margin-right: auto; min-width: 0; flex: 1; }
  .player-title { font-size: 16px; font-weight: 700; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
  .player-subtitle { font-size: 12px; color: rgba(255,255,255,0.72); margin-top: 2px; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
  .hud-select {
    background: rgba(20,24,34,0.82);
    color: #fff;
    border: 1px solid rgba(255,255,255,0.22);
    border-radius: 99px;
    padding: 6px 11px;
    font-size: 12px;
    font-weight: 600;
    outline: none;
    cursor: pointer;
    flex-shrink: 0;
    max-width: 160px;
  }
  .player-hud-bottom {
    position: absolute;
    left: 20px;
    right: 20px;
    bottom: 20px;
    padding: 14px 18px;
    border-radius: 18px;
    background: rgba(18, 22, 32, 0.78);
    border: 1px solid rgba(255,255,255,0.16);
    backdrop-filter: blur(22px);
    z-index: 10;
  }
  .seekbar-wrap {
    position: relative;
    height: 18px;
    display: flex;
    align-items: center;
    cursor: pointer;
    margin-bottom: 6px;
  }
  .seekbar-bg {
    width: 100%;
    height: 5px;
    border-radius: 99px;
    background: rgba(255,255,255,0.22);
    position: relative;
    overflow: hidden;
  }
  .seekbar-wrap:hover .seekbar-bg { height: 7px; }
  .seekbar-buf {
    position: absolute;
    left: 0; top: 0; bottom: 0;
    background: rgba(0,164,220,0.48);
  }
  .seekbar-played {
    position: absolute;
    left: 0; top: 0; bottom: 0;
    background: #fff;
  }
  .time-row {
    display: flex;
    justify-content: space-between;
    font-size: 12px;
    color: rgba(255,255,255,0.82);
    font-variant-numeric: tabular-nums;
    margin-bottom: 10px;
  }
  .controls-row {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 16px;
  }
  .ctrl-group { display: flex; align-items: center; gap: 14px; }
  .ctrl-btn {
    background: rgba(255,255,255,0.12);
    border: 1px solid rgba(255,255,255,0.14);
    color: #fff;
    border-radius: 99px;
    padding: 8px 14px;
    font-size: 13px;
    font-weight: 600;
    cursor: pointer;
  }
  .ctrl-btn:hover { background: rgba(255,255,255,0.22); }
  .ctrl-btn.play-main { width: 44px; height: 44px; padding: 0; display: grid; place-items: center; background: #fff; color: #000; }
  .player-loading {
    position: absolute;
    padding: 16px 24px;
    border-radius: 14px;
    background: rgba(15,18,26,0.82);
    border: 1px solid rgba(255,255,255,0.15);
    font-size: 13.5px;
    display: none;
    align-items: center;
    gap: 10px;
    z-index: 8;
  }
  .player-loading.show { display: flex; }
  .spinner {
    width: 18px;
    height: 18px;
    border: 2.5px solid rgba(255,255,255,0.25);
    border-top-color: var(--accent);
    border-radius: 50%;
    animation: spin 0.8s linear infinite;
  }
  @keyframes spin { to { transform: rotate(360deg); } }

  /* Photo Lightbox */
  .lightbox {
    position: fixed;
    inset: 0;
    background: rgba(0,0,0,0.95);
    z-index: 1100;
    display: none;
    flex-direction: column;
    align-items: center;
    justify-content: center;
    padding: 36px;
  }
  .lightbox.open { display: flex; }
  .lightbox img { max-width: 92vw; max-height: 82vh; border-radius: 10px; object-fit: contain; }
  .lightbox-bar {
    position: absolute;
    top: 20px; left: 26px; right: 26px;
    display: flex;
    justify-content: space-between;
    align-items: center;
  }

  .empty {
    text-align: center;
    padding: 100px 20px;
    color: var(--muted);
    font-size: 15px;
  }

  @media (max-width: 820px) {
    .sidebar { display: none; }
    .search-box { width: 170px; }
    .hero { height: 260px; }
    .hero-title { font-size: 24px; }
  }
</style>
</head>
<body>
<div class="app">
  <aside class="sidebar">
    <div class="brand">
      <div class="brand-mark">
        <svg viewBox="0 0 24 24"><path d="M8 5v14l11-7z"/></svg>
      </div>
      <div>
        <div class="brand-title">Lumina</div>
        <div class="brand-sub" id="serverHostSub">局域网远程访问</div>
      </div>
    </div>

    <div class="nav-section">浏览</div>
    <div class="nav-item active" data-nav="home">
      <svg viewBox="0 0 24 24" fill="currentColor"><path d="M10 20v-6h4v6h5v-8h3L12 3 2 12h3v8z"/></svg>
      <span>首页</span>
    </div>
    <div class="nav-item" data-nav="movies">
      <svg viewBox="0 0 24 24" fill="currentColor"><path d="M18 4l2 4h-3l-2-4h-2l2 4h-3l-2-4H8l2 4H7L5 4H4a2 2 0 0 0-2 2v12a2 2 0 0 0 2 2h16a2 2 0 0 0 2-2V4h-4z"/></svg>
      <span>电影</span>
      <span class="nav-meta" id="countMovies">0</span>
    </div>
    <div class="nav-item" data-nav="shows">
      <svg viewBox="0 0 24 24" fill="currentColor"><path d="M21 3H3a2 2 0 0 0-2 2v12a2 2 0 0 0 2 2h5v2h8v-2h5a2 2 0 0 0 2-2V5a2 2 0 0 0-2-2zm0 14H3V5h18v12z"/></svg>
      <span>剧集</span>
      <span class="nav-meta" id="countShows">0</span>
    </div>
    <div class="nav-item" data-nav="homeMedia">
      <svg viewBox="0 0 24 24" fill="currentColor"><path d="M21 19V5a2 2 0 0 0-2-2H5a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h14a2 2 0 0 0 2-2zM8.5 13.5l2.5 3 3.5-4.5 4.5 6H5l3.5-4.5z"/></svg>
      <span>家庭视频与照片</span>
      <span class="nav-meta" id="countHomeMedia">0</span>
    </div>

    <div class="nav-section">媒体库</div>
    <div id="sourceNavList"></div>

    <div class="sidebar-footer">
      <div><span class="status-dot"></span>Mac 硬件转码服务在线</div>
      <div id="serverVersionLine">Lumina Remote (IPv4)</div>
    </div>
  </aside>

  <main class="main">
    <header class="topbar">
      <div class="page-title" id="pageTitle">首页</div>
      <div class="search-box">
        <svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="rgba(255,255,255,0.55)" stroke-width="2.2">
          <circle cx="11" cy="11" r="8"/><path d="m21 21-4.3-4.3"/>
        </svg>
        <input id="searchInput" type="search" placeholder="搜索影片、剧集、文件名..." />
      </div>
      <button class="icon-btn" id="refreshBtn" title="刷新媒体库">
        <svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2">
          <path d="M21 12a9 9 0 1 1-2.64-6.36L21 8"/><path d="M21 3v5h-5"/>
        </svg>
      </button>
    </header>
    <div class="content" id="content"></div>
  </main>
</div>

<!-- Full-bleed Web Player Overlay -->
<div class="player-overlay" id="playerOverlay">
  <div class="player-stage" id="playerStage">
    <video id="videoEl" playsinline crossorigin="anonymous"></video>

    <div class="player-loading" id="playerLoading">
      <div class="spinner"></div>
      <span id="playerLoadingText">正在由 Mac 硬件实时转码加载...</span>
    </div>

    <div class="player-hud-top">
      <button class="back-btn" id="closePlayerBtn">← 返回</button>
      <div class="player-title-wrap">
        <div class="player-title" id="playerTitle"></div>
        <div class="player-subtitle" id="playerMeta"></div>
      </div>
      <select class="hud-select" id="qualitySelect" title="画质与码率">
        <option value="original" selected>原画</option>
        <option value="1080p_12m">1080p · 12 Mbps</option>
        <option value="1080p_6m">1080p · 6 Mbps</option>
        <option value="720p_3m">720p · 3 Mbps</option>
        <option value="480p_1.5m">480p · 1.5 Mbps</option>
      </select>
      <select class="hud-select" id="subtitleSelect" title="字幕">
        <option value="-1">字幕：关闭</option>
      </select>
      <select class="hud-select" id="speedSelect" title="倍速">
        <option value="0.75">0.75x</option>
        <option value="1" selected>1.0x</option>
        <option value="1.25">1.25x</option>
        <option value="1.5">1.5x</option>
        <option value="2">2.0x</option>
      </select>
    </div>

    <div class="player-hud-bottom">
      <div class="seekbar-wrap" id="seekbarWrap">
        <div class="seekbar-bg">
          <div class="seekbar-buf" id="seekbarBuf" style="width:0%"></div>
          <div class="seekbar-played" id="seekbarPlayed" style="width:0%"></div>
        </div>
      </div>
      <div class="time-row">
        <span id="timeElapsed">0:00 / 0:00</span>
        <span id="streamModeHint">VideoToolbox 硬件转码</span>
        <span id="timeRemain">-0:00</span>
      </div>
      <div class="controls-row">
        <div class="ctrl-group">
          <button class="ctrl-btn" id="muteBtn">音量</button>
          <input id="volSlider" type="range" min="0" max="1" step="0.05" value="1" style="width:90px;accent-color:#fff;" />
        </div>
        <div class="ctrl-group">
          <button class="ctrl-btn" id="back10Btn">-10s</button>
          <button class="ctrl-btn play-main" id="playPauseBtn">❚❚</button>
          <button class="ctrl-btn" id="fwd10Btn">+10s</button>
        </div>
        <div class="ctrl-group">
          <button class="ctrl-btn" id="nextEpBtn" style="display:none;">下一集 ›</button>
          <button class="ctrl-btn" id="fsBtn">全屏</button>
        </div>
      </div>
    </div>
  </div>
</div>

<!-- Photo Lightbox -->
<div class="lightbox" id="lightbox">
  <div class="lightbox-bar">
    <button class="back-btn" id="closeLightboxBtn">← 返回</button>
    <div id="lightboxTitle" style="font-weight:600;"></div>
    <div style="width:68px;"></div>
  </div>
  <img id="lightboxImg" alt="" />
</div>

<script>
(() => {
  const state = {
    info: null,
    lib: null,
    nav: 'home',
    sourceId: null,
    selectedSeries: null,
    selectedSeason: 1,
    search: '',
    playingItem: null,
    streamOffset: 0,
    isTranscoded: true,
    progressTimer: null,
    currentSubtitles: []
  };

  const $ = (id) => document.getElementById(id);
  const videoEl = $('videoEl');

  function esc(str) {
    return String(str ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
  }
  function fmtTime(sec) {
    sec = Math.max(0, Math.floor(sec || 0));
    const h = Math.floor(sec / 3600), m = Math.floor((sec % 3600) / 60), s = sec % 60;
    return h > 0 ? `${h}:${String(m).padStart(2,'0')}:${String(s).padStart(2,'0')}` : `${m}:${String(s).padStart(2,'0')}`;
  }

  async function loadAll() {
    const [infoRes, libRes] = await Promise.all([fetch('/api/info'), fetch('/api/library')]);
    state.info = await infoRes.json();
    state.lib = await libRes.json();
    $('serverHostSub').textContent = `${state.info.hostName} · 远程模式`;
    $('serverVersionLine').textContent = `Lumina v${state.info.version} · IPv4 :${state.info.port}`;
    $('countMovies').textContent = state.info.counts.movies;
    $('countShows').textContent = state.info.counts.shows;
    $('countHomeMedia').textContent = state.info.counts.homeMedia;
    renderSourceSidebar();
    renderMain();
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
        updateNavHighlight();
        renderMain();
      };
    });
  }

  function updateNavHighlight() {
    document.querySelectorAll('.nav-item[data-nav]').forEach(n => {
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
        $('backSeriesBtn').onclick = () => { state.selectedSeries = null; renderMain(); };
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
          btn.onclick = () => { state.selectedSeason = Number(btn.dataset.season); renderMain(); };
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
      container.innerHTML = html || `<div class="empty">Mac 端媒体库暂无视频，请在 Lumina 应用中添加媒体库。</div>`;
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
        renderMain();
      };
    });
  }

  // --- Photo Lightbox ---
  function openPhotoLightbox(item) {
    $('lightboxTitle').textContent = item.title;
    $('lightboxImg').src = `/api/photo/${item.id}`;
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

  async function openPlayer(item, fromZero = false) {
    state.playingItem = item;
    $('playerOverlay').classList.add('open');
    const needEpSuffix = item.episodeCode && !(item.title || '').includes(item.episodeCode);
    $('playerTitle').textContent = needEpSuffix ? `${item.title} · ${item.episodeCode}` : item.title;
    $('playerMeta').textContent = [item.sourceKind, item.resolutionBadge, item.videoCodec, item.audioCodec, item.formattedFileSize].filter(Boolean).join(' · ');

    const nextEp = findNextEpisode(item);
    $('nextEpBtn').style.display = nextEp ? 'inline-block' : 'none';
    $('nextEpBtn').onclick = () => nextEp && openPlayer(nextEp, false);

    $('qualitySelect').value = 'original';
    const startAt = (!fromZero && item.isInProgress) ? Math.floor(item.playbackPosition) : 0;

    // Fetch available subtitles asynchronously
    $('subtitleSelect').innerHTML = '<option value="-1">字幕：关闭</option>';
    state.currentSubtitles = [];
    fetch(`/api/subtitles/${item.id}`).then(r => r.json()).then(d => {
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

  function startStreamAt(seconds) {
    const item = state.playingItem;
    if (!item) return;
    const q = $('qualitySelect').value;
    const useDirect = (q === 'original' && item.directPlayable);
    const useRemux = (q === 'original' && !useDirect && item.remuxable);
    state.isTranscoded = !useDirect;
    state.streamOffset = useDirect ? 0 : Math.max(0, seconds);

    $('playerLoading').classList.add('show');
    if (useDirect) {
      $('playerLoadingText').textContent = '正在加载原画流...';
      $('streamModeHint').textContent = '原画直连';
    } else if (useRemux) {
      $('playerLoadingText').textContent = '正在无损封装原画视频流...';
      $('streamModeHint').textContent = '原画无损封装';
    } else if (q === 'original') {
      $('playerLoadingText').textContent = '正在由 Mac 硬件无损高码转码...';
      $('streamModeHint').textContent = '原画 · Mac 硬件转码';
    } else {
      const labelMap = { '1080p_12m': '1080p 12M', '1080p_6m': '1080p 6M', '720p_3m': '720p 3M', '480p_1.5m': '480p 1.5M' };
      $('playerLoadingText').textContent = '正在由 Mac 硬件实时转码...';
      $('streamModeHint').textContent = `${labelMap[q] || q} · Mac 硬件转码`;
    }

    // Remove existing text tracks
    videoEl.querySelectorAll('track').forEach(t => t.remove());

    if (useDirect) {
      videoEl.src = `/api/direct/${item.id}.mp4`;
      videoEl.currentTime = Math.max(0, seconds);
    } else {
      videoEl.src = `/api/transcode/${item.id}.mp4?ss=${state.streamOffset.toFixed(1)}&q=${encodeURIComponent(q)}`;
    }
    videoEl.playbackRate = Number($('speedSelect').value) || 1;
    videoEl.play().catch(() => {});
  }

  function effectiveCurrentTime() {
    return state.isTranscoded ? (state.streamOffset + (videoEl.currentTime || 0)) : (videoEl.currentTime || 0);
  }

  function reportProgress() {
    const item = state.playingItem;
    if (!item || videoEl.paused) return;
    const pos = effectiveCurrentTime();
    if (pos < 2) return;
    fetch(`/api/items/${item.id}/progress`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ position: pos, duration: item.duration || videoEl.duration || 0 })
    }).catch(() => {});
  }

  function closePlayer() {
    reportProgress();
    clearInterval(state.progressTimer);
    videoEl.pause();
    videoEl.removeAttribute('src');
    videoEl.load();
    $('playerOverlay').classList.remove('open');
    state.playingItem = null;
    loadAll();
  }

  videoEl.addEventListener('playing', () => {
    $('playerLoading').classList.remove('show');
    $('playPauseBtn').textContent = '❚❚';
  });
  videoEl.addEventListener('waiting', () => {
    $('playerLoading').classList.add('show');
  });
  videoEl.addEventListener('pause', () => { $('playPauseBtn').textContent = '▶'; });
  videoEl.addEventListener('timeupdate', () => {
    const item = state.playingItem;
    if (!item) return;
    const dur = item.duration > 1 ? item.duration : (videoEl.duration || 0);
    const cur = effectiveCurrentTime();
    const ratio = dur > 0 ? Math.min(1, Math.max(0, cur / dur)) : 0;
    $('seekbarPlayed').style.width = `${(ratio * 100).toFixed(2)}%`;
    $('timeElapsed').textContent = `${fmtTime(cur)} / ${fmtTime(dur)}`;
    $('timeRemain').textContent = `-${fmtTime(Math.max(0, dur - cur))}`;
    if (videoEl.buffered.length && dur > 0) {
      const bufEnd = (state.isTranscoded ? state.streamOffset : 0) + videoEl.buffered.end(videoEl.buffered.length - 1);
      $('seekbarBuf').style.width = `${Math.min(100, (bufEnd / dur) * 100).toFixed(2)}%`;
    }
  });

  $('seekbarWrap').onclick = (e) => {
    const item = state.playingItem;
    if (!item) return;
    const dur = item.duration > 1 ? item.duration : (videoEl.duration || 0);
    if (!dur) return;
    const rect = $('seekbarWrap').getBoundingClientRect();
    const ratio = Math.min(1, Math.max(0, (e.clientX - rect.left) / rect.width));
    const target = ratio * dur;
    if (state.isTranscoded) {
      startStreamAt(target);
    } else {
      videoEl.currentTime = target;
    }
  };

  $('closePlayerBtn').onclick = closePlayer;
  $('playPauseBtn').onclick = () => videoEl.paused ? videoEl.play() : videoEl.pause();
  $('back10Btn').onclick = () => {
    const target = Math.max(0, effectiveCurrentTime() - 10);
    state.isTranscoded ? startStreamAt(target) : (videoEl.currentTime = target);
  };
  $('fwd10Btn').onclick = () => {
    const dur = state.playingItem?.duration || videoEl.duration || 0;
    const target = dur ? Math.min(dur, effectiveCurrentTime() + 10) : effectiveCurrentTime() + 10;
    state.isTranscoded ? startStreamAt(target) : (videoEl.currentTime = target);
  };
  $('muteBtn').onclick = () => { videoEl.muted = !videoEl.muted; $('muteBtn').textContent = videoEl.muted ? '已静音' : '音量'; };
  $('volSlider').oninput = (e) => { videoEl.volume = Number(e.target.value); videoEl.muted = false; };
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

  // Sidebar & Topbar Events
  document.querySelectorAll('.nav-item[data-nav]').forEach(el => {
    el.onclick = () => {
      state.nav = el.dataset.nav;
      state.sourceId = null;
      state.selectedSeries = null;
      state.search = '';
      $('searchInput').value = '';
      updateNavHighlight();
      renderMain();
    };
  });
  $('searchInput').oninput = (e) => {
    state.search = e.target.value;
    renderMain();
  };
  $('refreshBtn').onclick = async () => {
    await fetch('/api/scan', { method: 'POST' });
    setTimeout(loadAll, 800);
  };

  window.addEventListener('keydown', (e) => {
    if (!$('playerOverlay').classList.contains('open')) return;
    if (e.code === 'Space') { e.preventDefault(); $('playPauseBtn').click(); }
    else if (e.code === 'ArrowLeft') $('back10Btn').click();
    else if (e.code === 'ArrowRight') $('fwd10Btn').click();
    else if (e.code === 'Escape') closePlayer();
    else if (e.key === 'f' || e.key === 'F') $('fsBtn').click();
    else if (e.key === 'm' || e.key === 'M') $('muteBtn').click();
  });

  loadAll();
})();
</script>
</body>
</html>
"""#
}
