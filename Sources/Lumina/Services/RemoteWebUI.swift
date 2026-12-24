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
    /* Unified Design Tokens (mirrored 1:1 with LuminaUI in SwiftUI) */
    --fs-hero: 32px;
    --fs-section: 20px;
    --fs-page: 18px;
    --fs-body: 14px;
    --fs-sub: 13px;
    --fs-caption: 12px;
    --fs-micro: 11px;
    --btn-icon: 34px;
    --btn-player: 36px;
    --r-xs: 6px;
    --r-sm: 8px;
    --r-md: 12px;
    --r-lg: 16px;
    --r-hero: 20px;
    --r-pill: 999px;
    --radius: var(--r-md);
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
    transition: background 0.25s ease;
  }
  .app.private-mode {
    background:
      radial-gradient(ellipse 75% 50% at 55% 0%, rgba(99,102,241,0.18), transparent 72%),
      #0c0a16;
  }
  .app.private-mode .sidebar {
    background: rgba(16, 13, 28, 0.94);
    border-right-color: rgba(129,140,248,0.18);
  }
  .app.private-mode .nav-item.active {
    background: rgba(99,102,241,0.24);
  }
  .app.private-mode .brand-sub {
    color: #a5b4fc;
  }
  .lock-pill {
    display: inline-flex;
    align-items: center;
    gap: 6px;
    height: var(--btn-icon);
    padding: 0 13px;
    border-radius: var(--r-pill);
    background: rgba(99,102,241,0.78);
    border: 1px solid rgba(165,180,252,0.55);
    color: #fff;
    font-size: var(--fs-caption);
    font-weight: 600;
    cursor: pointer;
    white-space: nowrap;
    transition: background 0.15s;
  }
  .lock-pill:hover { background: rgba(99,102,241,0.95); }
  .clear-priv-btn {
    width: 100%;
    padding: 8px 10px;
    border-radius: var(--r-sm);
    background: rgba(255,255,255,0.07);
    border: 1px solid rgba(255,255,255,0.12);
    color: rgba(255,255,255,0.84);
    font-size: var(--fs-caption);
    cursor: pointer;
    transition: background 0.15s;
  }
  .clear-priv-btn:hover { background: rgba(255,255,255,0.14); color: #fff; }

  /* 4-Digit PIN Modal */
  .pin-modal {
    position: fixed;
    inset: 0;
    background: rgba(0,0,0,0.72);
    backdrop-filter: blur(14px);
    z-index: 1200;
    display: none;
    place-items: center;
  }
  .pin-modal.open { display: grid; }
  .pin-card {
    width: 348px;
    padding: 24px 24px 22px;
    border-radius: 18px;
    background: #141724;
    border: 1px solid rgba(255,255,255,0.14);
    box-shadow: 0 24px 60px rgba(0,0,0,0.6);
    text-align: center;
    position: relative;
  }
  .pin-close {
    position: absolute;
    top: 14px;
    right: 14px;
    width: 28px;
    height: 28px;
    border-radius: 50%;
    border: none;
    background: rgba(255,255,255,0.08);
    color: rgba(255,255,255,0.7);
    cursor: pointer;
    font-size: 14px;
  }
  .pin-icon {
    width: 50px;
    height: 50px;
    border-radius: 50%;
    margin: 2px auto 12px;
    background: rgba(99,102,241,0.22);
    color: #a5b4fc;
    display: grid;
    place-items: center;
  }
  .pin-title { font-size: 18px; font-weight: 700; margin-bottom: 5px; }
  .pin-sub { font-size: 12px; color: var(--muted); line-height: 1.5; margin-bottom: 18px; }
  .pin-dots {
    display: flex;
    justify-content: center;
    gap: 12px;
    margin-bottom: 14px;
  }
  .pin-box {
    width: 48px;
    height: 54px;
    border-radius: 12px;
    background: rgba(255,255,255,0.06);
    border: 1px solid rgba(255,255,255,0.16);
    display: grid;
    place-items: center;
    transition: border-color 0.14s, background 0.14s;
  }
  .pin-box.filled {
    background: rgba(99,102,241,0.22);
    border-color: rgba(129,140,248,0.85);
  }
  .pin-box.filled::after {
    content: "";
    width: 11px;
    height: 11px;
    border-radius: 50%;
    background: #fff;
  }
  .pin-msg {
    min-height: 18px;
    font-size: 12px;
    color: #fb923c;
    margin-bottom: 14px;
  }
  .pin-msg.muted { color: var(--muted); }
  .pin-pad {
    display: grid;
    grid-template-columns: repeat(3, 1fr);
    gap: 9px;
    max-width: 230px;
    margin: 0 auto;
  }
  .pin-key {
    height: 40px;
    border-radius: 10px;
    border: 1px solid rgba(255,255,255,0.10);
    background: rgba(255,255,255,0.08);
    color: #fff;
    font-size: 17px;
    font-weight: 500;
    cursor: pointer;
  }
  .pin-key:hover { background: rgba(255,255,255,0.15); }
  .pin-key:disabled { opacity: 0.35; cursor: not-allowed; }
  .pin-shake { animation: pinShake 0.28s ease; }
  @keyframes pinShake {
    0%, 100% { transform: translateX(0); }
    25% { transform: translateX(-8px); }
    55% { transform: translateX(8px); }
    80% { transform: translateX(-4px); }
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
  .brand-title { font-size: 16px; font-weight: 700; letter-spacing: 0.2px; }
  .brand-sub { font-size: var(--fs-micro); color: var(--muted); white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
  .nav-section {
    font-size: var(--fs-micro);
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
    border-radius: var(--r-sm);
    cursor: pointer;
    font-size: var(--fs-body);
    color: rgba(255,255,255,0.82);
    transition: background 0.16s, color 0.16s;
    user-select: none;
  }
  .nav-item:hover { background: rgba(255,255,255,0.07); color: #fff; }
  .nav-item.active { background: var(--accent-soft); color: #fff; font-weight: 600; }
  .nav-item svg { width: 16px; height: 16px; opacity: 0.85; flex-shrink: 0; }
  .nav-meta {
    margin-left: auto;
    font-size: var(--fs-micro);
    color: var(--muted);
    background: rgba(255,255,255,0.07);
    padding: 2px 7px;
    border-radius: var(--r-pill);
  }
  .sidebar-footer {
    margin-top: auto;
    padding: 12px 10px 2px;
    border-top: 1px solid var(--border);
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
    font-size: var(--fs-page);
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
    border-radius: var(--r-pill);
    cursor: pointer;
    font-size: var(--fs-sub);
    white-space: nowrap;
    flex-shrink: 0;
  }
  .back-btn:hover { background: rgba(255,255,255,0.18); }
  .search-box {
    display: flex;
    align-items: center;
    gap: 8px;
    height: var(--btn-icon);
    background: rgba(255,255,255,0.07);
    border: 1px solid var(--border);
    border-radius: var(--r-pill);
    padding: 0 14px;
    width: 260px;
  }
  .search-box input {
    background: none;
    border: none;
    outline: none;
    color: #fff;
    font-size: var(--fs-sub);
    width: 100%;
  }
  .search-box input::placeholder { color: var(--muted); }
  .icon-btn {
    width: var(--btn-icon);
    height: var(--btn-icon);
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
    border-radius: var(--r-hero);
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
    font-size: var(--fs-micro);
    font-weight: 700;
    padding: 3px 8px;
    border-radius: var(--r-xs);
    background: rgba(0,0,0,0.58);
    border: 1px solid rgba(255,255,255,0.18);
    color: #fff;
  }
  .pill.accent { background: rgba(255,255,255,0.94); color: #000; border-color: transparent; }
  .pill.cyan { background: var(--accent); color: #fff; border-color: transparent; }
  .hero-title {
    font-size: var(--fs-hero);
    font-weight: 800;
    line-height: 1.15;
    margin-bottom: 6px;
    text-shadow: 0 4px 18px rgba(0,0,0,0.55);
  }
  .hero-sub { font-size: var(--fs-body); color: rgba(255,255,255,0.75); margin-bottom: 18px; }
  .btn-row { display: flex; gap: 12px; align-items: center; }
  .btn-primary {
    background: #fff;
    color: #000;
    border: none;
    border-radius: var(--r-pill);
    padding: 10px 22px;
    font-size: var(--fs-body);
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
    border-radius: var(--r-pill);
    padding: 10px 16px;
    font-size: var(--fs-sub);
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
  .section-head h2 { font-size: var(--fs-section); font-weight: 700; }
  .section-count { font-size: var(--fs-sub); color: var(--muted); }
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
    padding: 18px 24px 40px;
    background: linear-gradient(to bottom, rgba(0,0,0,0.78) 0%, rgba(0,0,0,0.32) 60%, transparent 100%);
    display: flex;
    align-items: center;
    gap: 10px;
    z-index: 10;
    max-width: 100%;
    overflow: hidden;
    transition: opacity 0.25s ease;
  }
  .player-title-wrap { margin-right: auto; min-width: 0; flex: 1; }
  .player-title { font-size: 16px; font-weight: 600; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
  .player-subtitle { font-size: 11.5px; color: rgba(255,255,255,0.62); margin-top: 2px; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
  .hud-select {
    background: rgba(255,255,255,0.10);
    color: rgba(255,255,255,0.92);
    border: 1px solid rgba(255,255,255,0.14);
    border-radius: 8px;
    padding: 5px 10px;
    font-size: 12px;
    font-weight: 500;
    outline: none;
    cursor: pointer;
    flex-shrink: 0;
    max-width: 150px;
    backdrop-filter: blur(12px);
    transition: background 0.15s;
  }
  .hud-select:hover { background: rgba(255,255,255,0.18); }

  /* Sleek cinematic bottom HUD (Apple TV / YouTube / Jellyfin style) */
  .player-hud-bottom {
    position: absolute;
    left: 0;
    right: 0;
    bottom: 0;
    padding: 44px 26px 18px;
    background: linear-gradient(to top, rgba(0,0,0,0.88) 0%, rgba(0,0,0,0.48) 58%, transparent 100%);
    z-index: 10;
    transition: opacity 0.25s ease;
  }
  .player-stage.hud-hidden .player-hud-top,
  .player-stage.hud-hidden .player-hud-bottom {
    opacity: 0;
    pointer-events: none;
  }
  .player-stage.hud-hidden { cursor: none; }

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
    height: 3.5px;
    border-radius: 99px;
    background: rgba(255,255,255,0.22);
    position: relative;
    transition: height 0.14s ease;
  }
  .seekbar-wrap:hover .seekbar-bg { height: 5.5px; }
  .seekbar-buf {
    position: absolute;
    left: 0; top: 0; bottom: 0;
    border-radius: 99px;
    background: rgba(255,255,255,0.36);
  }
  .seekbar-played {
    position: absolute;
    left: 0; top: 0; bottom: 0;
    border-radius: 99px;
    background: #fff;
  }
  .seekbar-thumb {
    position: absolute;
    top: 50%;
    width: 12px;
    height: 12px;
    border-radius: 50%;
    background: #fff;
    box-shadow: 0 0 8px rgba(0,0,0,0.6);
    transform: translate(-50%, -50%) scale(0);
    transition: transform 0.14s ease;
    pointer-events: none;
  }
  .seekbar-wrap:hover .seekbar-thumb { transform: translate(-50%, -50%) scale(1); }
  .seekbar-preview {
    position: absolute;
    bottom: 24px;
    transform: translateX(-50%);
    width: 176px;
    height: 99px;
    border-radius: 10px;
    overflow: hidden;
    background: #10131c;
    border: 1px solid rgba(255,255,255,0.26);
    box-shadow: 0 12px 30px rgba(0,0,0,0.68);
    pointer-events: none;
    opacity: 0;
    transition: opacity 0.14s ease;
    display: grid;
    place-items: center;
  }
  .seekbar-wrap:hover .seekbar-preview { opacity: 1; }
  .seekbar-preview img {
    width: 100%;
    height: 100%;
    object-fit: cover;
    display: none;
    transition: opacity 0.14s ease, filter 0.14s ease;
  }
  .seekbar-preview img.loaded { display: block; }
  .seekbar-preview.loading img.loaded {
    opacity: 0.42;
    filter: blur(1.5px);
  }
  .seekbar-preview-time {
    position: absolute;
    bottom: 6px;
    left: 50%;
    transform: translateX(-50%);
    padding: 2px 8px;
    border-radius: 99px;
    background: rgba(0,0,0,0.8);
    color: #fff;
    font-size: 11px;
    font-weight: 600;
    font-variant-numeric: tabular-nums;
    display: inline-flex;
    align-items: center;
    gap: 5px;
    white-space: nowrap;
  }
  .preview-spin {
    width: 9px;
    height: 9px;
    border-radius: 50%;
    border: 1.5px solid rgba(255,255,255,0.28);
    border-top-color: #fff;
    animation: spin 0.7s linear infinite;
    display: none;
  }
  .seekbar-preview.loading .preview-spin { display: inline-block; }
  .autoplay-gate {
    position: absolute;
    inset: 0;
    z-index: 11;
    display: none;
    place-items: center;
    background: rgba(0,0,0,0.45);
    backdrop-filter: blur(4px);
    cursor: pointer;
  }
  .autoplay-gate.show { display: grid; }
  .autoplay-play-btn {
    display: inline-flex;
    align-items: center;
    gap: 10px;
    padding: 13px 26px;
    border-radius: 99px;
    border: 1px solid rgba(255,255,255,0.28);
    background: rgba(255,255,255,0.95);
    color: #0b0d14;
    font-size: 15px;
    font-weight: 700;
    cursor: pointer;
    box-shadow: 0 12px 34px rgba(0,0,0,0.55);
    transition: transform 0.14s ease;
  }
  .autoplay-play-btn:hover { transform: scale(1.04); }
  .player-error-gate {
    position: absolute;
    inset: 0;
    z-index: 13;
    display: none;
    place-items: center;
    background: rgba(8,10,16,0.78);
    backdrop-filter: blur(8px);
  }
  .player-error-gate.show { display: grid; }
  .player-error-card {
    padding: 22px 26px;
    border-radius: 16px;
    background: rgba(20,23,33,0.94);
    border: 1px solid rgba(255,255,255,0.14);
    text-align: center;
    max-width: 360px;
    display: flex;
    flex-direction: column;
    align-items: center;
    gap: 12px;
  }
  .player-error-msg { font-size: 14px; color: rgba(255,255,255,0.88); line-height: 1.5; }
  .toast-bar {
    position: fixed;
    bottom: 24px;
    left: 50%;
    transform: translateX(-50%) translateY(14px);
    padding: 9px 18px;
    border-radius: 99px;
    background: rgba(22,25,36,0.92);
    border: 1px solid rgba(255,255,255,0.18);
    backdrop-filter: blur(14px);
    color: #fff;
    font-size: 13px;
    font-weight: 500;
    z-index: 2000;
    pointer-events: none;
    opacity: 0;
    transition: opacity 0.18s ease, transform 0.18s ease;
    box-shadow: 0 10px 28px rgba(0,0,0,0.45);
  }
  .toast-bar.show { opacity: 1; transform: translateX(-50%) translateY(0); }
  .toast-bar.err { border-color: rgba(251,146,60,0.55); color: #fdba74; }
  .seek-blur-backdrop {
    position: absolute;
    inset: 0;
    width: 100%;
    height: 100%;
    object-fit: contain;
    filter: blur(8px) brightness(0.85);
    opacity: 0;
    pointer-events: none;
    transition: opacity 0.22s ease;
    z-index: 4;
  }
  .seek-blur-backdrop.show { opacity: 1; }
  .web-osd {
    position: absolute;
    top: 50%;
    left: 50%;
    transform: translate(-50%, -50%);
    padding: 9px 18px;
    border-radius: 99px;
    background: rgba(15,18,26,0.78);
    border: 1px solid rgba(255,255,255,0.18);
    backdrop-filter: blur(12px);
    color: #fff;
    font-size: 15px;
    font-weight: 600;
    pointer-events: none;
    opacity: 0;
    transition: opacity 0.16s ease;
    z-index: 12;
  }
  .web-osd.show { opacity: 1; }

  .controls-row {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 12px;
    height: 36px;
  }
  .ctrl-group { display: flex; align-items: center; gap: 4px; }
  .ctrl-icon-btn {
    width: var(--btn-player);
    height: var(--btn-player);
    border-radius: 50%;
    border: none;
    background: transparent;
    color: rgba(255,255,255,0.9);
    display: grid;
    place-items: center;
    cursor: pointer;
    transition: background 0.14s ease, transform 0.12s ease, color 0.14s;
  }
  .ctrl-icon-btn:hover { background: rgba(255,255,255,0.14); color: #fff; }
  .ctrl-icon-btn:active { transform: scale(0.92); }
  .ctrl-icon-btn svg { width: 18px; height: 18px; }
  .ctrl-icon-btn.play-main svg { width: 22px; height: 22px; }
  .time-label {
    font-size: var(--fs-caption);
    color: rgba(255,255,255,0.85);
    font-variant-numeric: tabular-nums;
    margin-left: 8px;
    user-select: none;
  }
  .time-label .time-muted { color: rgba(255,255,255,0.48); }
  .vol-wrap {
    display: flex;
    align-items: center;
    gap: 4px;
    margin-left: 2px;
  }
  .vol-slider {
    -webkit-appearance: none;
    appearance: none;
    width: 72px;
    height: 3.5px;
    border-radius: 99px;
    background: rgba(255,255,255,0.26);
    outline: none;
    cursor: pointer;
  }
  .vol-slider::-webkit-slider-thumb {
    -webkit-appearance: none;
    appearance: none;
    width: 11px;
    height: 11px;
    border-radius: 50%;
    background: #fff;
    cursor: pointer;
  }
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
<div class="app" id="appRoot">
  <aside class="sidebar">
    <div class="brand">
      <div class="brand-mark">
        <svg viewBox="0 0 24 24"><path d="M8 5v14l11-7z"/></svg>
      </div>
      <div>
        <div class="brand-title">Lumina</div>
        <div class="brand-sub" id="serverHostSub"></div>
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
      <button class="clear-priv-btn" id="clearPrivProgressBtn">清理观看进度</button>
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
      <button class="icon-btn" id="privateKeyBtn" title="隐私空间" style="display:none;">
        <svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
          <circle cx="7.5" cy="15.5" r="5.5"/><path d="m21 2-9.6 9.6"/><path d="m15.5 7.5 3 3L22 7l-3-3"/>
        </svg>
      </button>
      <button class="lock-pill" id="privateLockBtn" style="display:none;" title="立即锁定并退出隐私空间 (Ctrl/⌘+Shift+L)">
        <svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round">
          <rect x="3" y="11" width="18" height="11" rx="2"/><path d="M7 11V7a5 5 0 0 1 9.9-1"/>
        </svg>
        <span>锁定退出</span>
      </button>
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
    <img class="seek-blur-backdrop" id="seekBlurBackdrop" alt="" />
    <div class="web-osd" id="webOsd"></div>

    <div class="player-loading" id="playerLoading">
      <div class="spinner"></div>
      <span id="playerLoadingText">正在加载...</span>
    </div>

    <div class="autoplay-gate" id="autoplayGate">
      <button class="autoplay-play-btn" id="autoplayPlayBtn" type="button">
        <svg width="16" height="16" viewBox="0 0 24 24" fill="currentColor"><path d="M7 5.2v13.6a1 1 0 0 0 1.5.86l11-6.8a1 1 0 0 0 0-1.72l-11-6.8A1 1 0 0 0 7 5.2z"/></svg>
        <span>点击开始播放</span>
      </button>
    </div>

    <div class="player-error-gate" id="playerErrorGate">
      <div class="player-error-card">
        <div class="player-error-msg" id="playerErrorMsg">播放中断，请检查 Mac 或网络连接</div>
        <div class="btn-row">
          <button class="btn-primary" id="playerRetryBtn" type="button">重试</button>
          <button class="btn-secondary" id="playerErrBackBtn" type="button">返回</button>
        </div>
      </div>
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
          <div class="seekbar-thumb" id="seekbarThumb" style="left:0%"></div>
        </div>
        <div class="seekbar-preview" id="seekbarPreview" style="left:88px">
          <img id="seekbarPreviewImg" alt="" />
          <div class="seekbar-preview-time" id="seekbarPreviewTime">
            <span class="preview-spin"></span>
            <span id="seekbarPreviewTimeText">0:00</span>
          </div>
        </div>
      </div>
      <div class="controls-row">
        <div class="ctrl-group">
          <button class="ctrl-icon-btn play-main" id="playPauseBtn" title="播放 / 暂停 (Space)">
            <svg viewBox="0 0 24 24" fill="currentColor"><rect x="6" y="4" width="4" height="16" rx="1.2"/><rect x="14" y="4" width="4" height="16" rx="1.2"/></svg>
          </button>
          <button class="ctrl-icon-btn" id="back10Btn" title="快退 10 秒 (←)">
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><path d="M3 12a9 9 0 1 0 3-6.7L3 8"/><path d="M3 3v5h5"/><text x="12" y="15.5" text-anchor="middle" fill="currentColor" stroke="none" font-size="7.5" font-weight="700">10</text></svg>
          </button>
          <button class="ctrl-icon-btn" id="fwd10Btn" title="快进 10 秒 (→)">
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><path d="M21 12a9 9 0 1 1-3-6.7L21 8"/><path d="M21 3v5h-5"/><text x="12" y="15.5" text-anchor="middle" fill="currentColor" stroke="none" font-size="7.5" font-weight="700">10</text></svg>
          </button>
          <div class="vol-wrap">
            <button class="ctrl-icon-btn" id="muteBtn" title="静音 (M)">
              <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><polygon points="11 5 6 9 2 9 2 15 6 15 11 19 11 5" fill="currentColor" stroke="none"/><path d="M15.5 8.5a5 5 0 0 1 0 7"/><path d="M18.8 5.8a9 9 0 0 1 0 12.4"/></svg>
            </button>
            <input class="vol-slider" id="volSlider" type="range" min="0" max="1" step="0.05" value="1" />
          </div>
          <span class="time-label" id="timeElapsed">0:00 <span class="time-muted">/ 0:00</span></span>
        </div>

        <div class="ctrl-group">
          <button class="ctrl-icon-btn" id="nextEpBtn" style="display:none;" title="下一集">
            <svg viewBox="0 0 24 24" fill="currentColor"><path d="M6 18l8.5-6L6 6v12zm10-12v12h2V6h-2z"/></svg>
          </button>
          <button class="ctrl-icon-btn" id="fsBtn" title="全屏 (F)">
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><path d="M8 3H5a2 2 0 0 0-2 2v3m18 0V5a2 2 0 0 0-2-2h-3m0 18h3a2 2 0 0 0 2-2v-3M3 16v3a2 2 0 0 0 2 2h3"/></svg>
          </button>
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

<!-- 4-Digit Private Space PIN Modal -->
<div class="pin-modal" id="pinModal">
  <div class="pin-card" id="pinCard">
    <button class="pin-close" id="pinCloseBtn">✕</button>
    <div class="pin-icon">
      <svg width="22" height="22" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
        <circle cx="7.5" cy="15.5" r="5.5"/><path d="m21 2-9.6 9.6"/><path d="m15.5 7.5 3 3L22 7l-3-3"/>
      </svg>
    </div>
    <div class="pin-title" id="pinTitle">解锁隐私空间</div>
    <div class="pin-sub" id="pinSub">输入 4 位密码</div>
    <div class="pin-dots" id="pinDots">
      <div class="pin-box"></div>
      <div class="pin-box"></div>
      <div class="pin-box"></div>
      <div class="pin-box"></div>
    </div>
    <div class="pin-msg muted" id="pinMsg"></div>
    <div class="pin-pad" id="pinPad">
      <button class="pin-key" data-digit="1">1</button>
      <button class="pin-key" data-digit="2">2</button>
      <button class="pin-key" data-digit="3">3</button>
      <button class="pin-key" data-digit="4">4</button>
      <button class="pin-key" data-digit="5">5</button>
      <button class="pin-key" data-digit="6">6</button>
      <button class="pin-key" data-digit="7">7</button>
      <button class="pin-key" data-digit="8">8</button>
      <button class="pin-key" data-digit="9">9</button>
      <div></div>
      <button class="pin-key" data-digit="0">0</button>
      <button class="pin-key" id="pinBackspaceBtn">⌫</button>
    </div>
  </div>
</div>

<div class="toast-bar" id="toastBar"></div>

<script>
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
        pushRoute(buildCurrentBrowsePath());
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

  // Sidebar & Topbar Events
  document.querySelectorAll('.nav-item[data-nav]').forEach(el => {
    el.onclick = () => {
      state.nav = el.dataset.nav;
      state.sourceId = null;
      state.selectedSeries = null;
      state.search = '';
      $('searchInput').value = '';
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
</script>
</body>
</html>
"""#
}
