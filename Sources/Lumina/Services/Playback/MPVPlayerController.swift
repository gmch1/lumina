import Foundation
import AppKit
import SwiftUI
import OpenGL.GL3
import IOKit.pwr_mgt
import CLibMPV

enum DecodeMode: String, CaseIterable, Identifiable, Hashable {
    case auto = "auto"
    case hardware = "hardware"
    case software = "software"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return "自动（硬解优先 · 异常自动软解）"
        case .hardware: return "强制硬件解码 (VideoToolbox)"
        case .software: return "软件解码 (CPU 多线程)"
        }
    }

    var shortLabel: String {
        switch self {
        case .auto: return "自动"
        case .hardware: return "硬解"
        case .software: return "软解"
        }
    }

    var mpvHwdecValue: String {
        switch self {
        case .auto: return "auto-safe"
        case .hardware: return "videotoolbox"
        case .software: return "no"
        }
    }
}

enum BufferPreset: String, CaseIterable, Identifiable, Hashable {
    case standard = "120MiB"
    case large = "250MiB"
    case huge = "384MiB"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .standard: return "标准缓冲 (120 MB)"
        case .large: return "大缓冲 (250 MB)"
        case .huge: return "超大缓冲 (384 MB)"
        }
    }

    var readaheadSecs: String {
        switch self {
        case .standard: return "30"
        case .large: return "60"
        case .huge: return "120"
        }
    }
}

struct PlayerTrack: Identifiable, Hashable {
    let id: Int
    let type: String // "audio" or "sub"
    let title: String
    let lang: String?
    let codec: String?
    let isExternal: Bool

    var displayName: String {
        var parts: [String] = []
        if !title.isEmpty { parts.append(title) }
        if let lang, !lang.isEmpty, !title.localizedCaseInsensitiveContains(lang) {
            parts.append(lang.uppercased())
        }
        if let codec, !codec.isEmpty {
            parts.append("(\(codec.uppercased()))")
        }
        if isExternal {
            parts.append("外挂")
        }
        return parts.isEmpty ? "轨道 #\(id)" : parts.joined(separator: " ")
    }
}

struct PlayerStats {
    var containerFormat: String = "-"
    var videoCodec: String = "-"
    var hwdecCurrent: String = "-"
    var resolution: String = "-"
    var fps: String = "-"
    var pixelFormat: String = "-"
    var colorGamma: String = "-"
    var videoBitrate: String = "-"
    var droppedFrames: Int = 0
    var audioCodec: String = "-"
    var audioChannels: String = "-"
    var audioSampleRate: String = "-"
    var cacheSeconds: Double = 0
}

/// Core Animation OpenGL layer driven by libmpv's OpenGL render context.
/// Composites natively underneath SwiftUI HUD controls with zero z-order glitches.
final class MPVOpenGLLayer: CAOpenGLLayer {
    weak var controller: MPVPlayerController?
    private var cglContextRef: CGLContextObj?
    private let drawFlagLock = NSLock()
    private var drawDispatchPending = false
    private var forceRedrawOnce = true
    private var playbackActive = false
    private var windowOccluded = false

    override var bounds: CGRect {
        didSet {
            if bounds.size != oldValue.size {
                drawFlagLock.lock()
                forceRedrawOnce = true
                drawFlagLock.unlock()
            }
        }
    }

    func setPlaybackActive(_ playing: Bool) {
        drawFlagLock.lock()
        playbackActive = playing
        let effectiveAsync = playing && !windowOccluded
        drawFlagLock.unlock()
        applyAsyncModeOnMain(effectiveAsync)
    }

    func setWindowOccluded(_ occluded: Bool) {
        drawFlagLock.lock()
        windowOccluded = occluded
        let effectiveAsync = playbackActive && !occluded
        if !occluded { forceRedrawOnce = true }
        drawFlagLock.unlock()
        applyAsyncModeOnMain(effectiveAsync)
    }

    private func applyAsyncModeOnMain(_ asyncEnabled: Bool) {
        let apply = { [weak self] in
            guard let self else { return }
            if self.isAsynchronous != asyncEnabled {
                self.isAsynchronous = asyncEnabled
                if !asyncEnabled {
                    self.setNeedsDisplay()
                }
            }
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    override init() {
        super.init()
        isAsynchronous = false
        isOpaque = true
        needsDisplayOnBoundsChange = true
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func copyCGLPixelFormat(forDisplayMask mask: UInt32) -> CGLPixelFormatObj {
        let attrs: [CGLPixelFormatAttribute] = [
            kCGLPFAOpenGLProfile, CGLPixelFormatAttribute(kCGLOGLPVersion_3_2_Core.rawValue),
            kCGLPFAAccelerated,
            kCGLPFADoubleBuffer,
            kCGLPFAColorSize, CGLPixelFormatAttribute(24),
            kCGLPFAAlphaSize, CGLPixelFormatAttribute(8),
            CGLPixelFormatAttribute(0)
        ]
        var pix: CGLPixelFormatObj?
        var npix: GLint = 0
        CGLChoosePixelFormat(attrs, &pix, &npix)
        if let pix {
            return pix
        }
        return super.copyCGLPixelFormat(forDisplayMask: mask)
    }

    override func copyCGLContext(forPixelFormat pf: CGLPixelFormatObj) -> CGLContextObj {
        let ctx = super.copyCGLContext(forPixelFormat: pf)
        cglContextRef = ctx
        CGLSetCurrentContext(ctx)
        controller?.attachRenderContext(cglContext: ctx)
        return ctx
    }

    override func canDraw(
        inCGLContext ctx: CGLContextObj,
        pixelFormat pf: CGLPixelFormatObj,
        forLayerTime t: CFTimeInterval,
        displayTime ts: UnsafePointer<CVTimeStamp>?
    ) -> Bool {
        return controller?.hasRenderContext ?? false ? {
            drawFlagLock.lock()
            let forced = forceRedrawOnce
            let asyncMode = playbackActive
            drawFlagLock.unlock()
            if forced || !asyncMode {
                return true
            }
            return controller?.pollNeedsRenderUpdate(cglContext: ctx) ?? false
        }() : false
    }

    override func draw(
        inCGLContext ctx: CGLContextObj,
        pixelFormat pf: CGLPixelFormatObj,
        forLayerTime t: CFTimeInterval,
        displayTime ts: UnsafePointer<CVTimeStamp>?
    ) {
        drawFlagLock.lock()
        drawDispatchPending = false
        forceRedrawOnce = false
        drawFlagLock.unlock()

        guard let controller else { return }
        CGLSetCurrentContext(ctx)
        var fbo: GLint = 0
        glGetIntegerv(GLenum(GL_DRAW_FRAMEBUFFER_BINDING), &fbo)

        let scale = contentsScale
        let width = max(1, Int32((bounds.size.width * scale).rounded()))
        let height = max(1, Int32((bounds.size.height * scale).rounded()))

        controller.renderFrame(fbo: fbo, width: width, height: height)
        glFlush()
        controller.reportFrameSwap()
    }

    func triggerDraw() {
        drawFlagLock.lock()
        if playbackActive && !windowOccluded {
            drawFlagLock.unlock()
            return
        }
        let occluded = windowOccluded
        if drawDispatchPending {
            drawFlagLock.unlock()
            return
        }
        drawDispatchPending = true
        forceRedrawOnce = true
        drawFlagLock.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.drawFlagLock.lock()
            self.drawDispatchPending = false
            self.drawFlagLock.unlock()
            if occluded {
                // Keep libmpv's advanced-control render queue pumped while window is hidden/minimized (audio playback!)
                if let ctx = self.cglContextRef {
                    _ = self.controller?.pollNeedsRenderUpdate(cglContext: ctx)
                }
            } else {
                self.setNeedsDisplay()
            }
        }
    }
}

final class MPVContainerNSView: NSView {
    let mpvLayer = MPVOpenGLLayer()
    private var occlusionObserver: NSObjectProtocol?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let obs = occlusionObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    override func makeBackingLayer() -> CALayer {
        mpvLayer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        return mpvLayer
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let obs = occlusionObserver {
            NotificationCenter.default.removeObserver(obs)
            occlusionObserver = nil
        }
        if let win = window {
            mpvLayer.contentsScale = win.backingScaleFactor
            mpvLayer.setWindowOccluded(!win.occlusionState.contains(.visible))
            occlusionObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: win,
                queue: .main
            ) { [weak self, weak win] _ in
                guard let self, let win else { return }
                self.mpvLayer.setWindowOccluded(!win.occlusionState.contains(.visible))
            }
        }
        mpvLayer.setNeedsDisplay()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if let scale = window?.backingScaleFactor {
            mpvLayer.contentsScale = scale
            mpvLayer.setNeedsDisplay()
        }
    }
}

private let openGLBundle: CFBundle? = CFBundleGetBundleWithIdentifier("com.apple.opengl" as CFString)

private func mpvGetGLProcAddress(_ ctx: UnsafeMutableRawPointer?, _ name: UnsafePointer<CChar>?) -> UnsafeMutableRawPointer? {
    guard let name, let openGLBundle else { return nil }
    let symbol = String(cString: name) as CFString
    return CFBundleGetFunctionPointerForName(openGLBundle, symbol)
}

private final class MPVCallbackBox {
    private let lock = NSLock()
    private weak var controller: MPVPlayerController?

    func bind(_ controller: MPVPlayerController) {
        lock.lock()
        self.controller = controller
        lock.unlock()
    }

    func get() -> MPVPlayerController? {
        lock.lock()
        defer { lock.unlock() }
        return controller
    }

    func clear() {
        lock.lock()
        controller = nil
        lock.unlock()
    }
}

/// Tracks active `MPVPlayerController` instances so `AppDelegate.applicationWillTerminate` (Cmd+Q)
/// flushes playback progress synchronously and tears down libmpv cleanly before Private Space locks.
final class ActivePlayerRegistry {
    static let shared = ActivePlayerRegistry()
    private let lock = NSLock()
    private var entries: [ObjectIdentifier: WeakBox] = [:]

    private struct WeakBox {
        weak var controller: MPVPlayerController?
    }

    func register(_ controller: MPVPlayerController) {
        lock.lock()
        entries[ObjectIdentifier(controller)] = WeakBox(controller: controller)
        entries = entries.filter { $0.value.controller != nil }
        lock.unlock()
    }

    func unregister(_ controller: MPVPlayerController) {
        lock.lock()
        entries.removeValue(forKey: ObjectIdentifier(controller))
        lock.unlock()
    }

    func shutdownAllForTermination() {
        lock.lock()
        let active = entries.values.compactMap(\.controller)
        entries.removeAll()
        lock.unlock()
        for controller in active {
            controller.shutdown(isTerminating: true)
        }
    }
}

private func mpvRenderUpdateCallback(_ ctx: UnsafeMutableRawPointer?) {
    guard let ctx else { return }
    let box = Unmanaged<MPVCallbackBox>.fromOpaque(ctx).takeUnretainedValue()
    box.get()?.handleRenderUpdate()
}

private func mpvEventWakeupCallback(_ ctx: UnsafeMutableRawPointer?) {
    guard let ctx else { return }
    let box = Unmanaged<MPVCallbackBox>.fromOpaque(ctx).takeUnretainedValue()
    box.get()?.handleEventWakeup()
}

/// High-frequency playback telemetry isolated from `MPVPlayerController` so 4Hz time/buffer/stats updates
/// only redraw the scrubber, buffering badge, and stats HUD — never re-evaluating the whole 1,500-line PlayerOverlayView!
final class PlaybackTelemetryModel: ObservableObject {
    @Published var currentTime: Double = 0
    @Published var bufferedFrom: Double = 0
    @Published var bufferedUntil: Double = 0
    @Published var bufferAheadSeconds: Double = 0
    @Published var bufferingPercent: Int = 0
    @Published var cacheSpeedBytesPerSec: Double = 0
    @Published var transcodeUntil: Double = 0
    @Published var transcodeSpeed: String = ""
    @Published var speedHistoryMBps: [Double] = []
    @Published var stats = PlayerStats()
}

/// Manages a libmpv playback instance with VideoToolbox hardware decoding,
/// CPU software decoding fallback, bitrate-transcoded stream offset tracking, and smooth resume.
final class MPVPlayerController: ObservableObject {
    /// Isolated high-frequency telemetry (observed strictly by scrubber, buffering overlay, and stats panel).
    let telemetry = PlaybackTelemetryModel()

    @Published var isPlaying = false
    @Published var isBuffering = true
    @Published var duration: Double = 0
    @Published var volume: Double = {
        let d = UserDefaults.standard
        return d.object(forKey: "lumina.player.volume") != nil ? min(max(d.double(forKey: "lumina.player.volume"), 0), 150) : 100
    }()
    @Published var isMuted: Bool = UserDefaults.standard.bool(forKey: "lumina.player.muted")
    @Published var playbackSpeed: Double = {
        let s = UserDefaults.standard.double(forKey: "lumina.player.speed")
        return (s >= 0.5 && s <= 2.0) ? s : 1.0
    }()
    @Published var decodeMode: DecodeMode = .auto
    @Published var bufferPreset: BufferPreset = .large
    @Published var audioTracks: [PlayerTrack] = []
    @Published var subtitleTracks: [PlayerTrack] = []
    @Published var selectedAudioId: Int = 0
    @Published var selectedSubId: Int = 0
    @Published var subDelay: Double = 0
    @Published var subFontSize: Int = {
        let sz = UserDefaults.standard.integer(forKey: "lumina.player.subFontSize")
        return (sz >= 24 && sz <= 76) ? sz : 46
    }()
    @Published var errorMessage: String?
    @Published var reachedEOF = false

    // Non-@Published read-only forwarders for imperative code paths (seeking, quality switching, progress save)
    var currentTime: Double {
        uiStateLock.lock()
        let exact = _latestTimePos
        uiStateLock.unlock()
        return exact > 0 ? exact : telemetry.currentTime
    }
    var bufferedFrom: Double { telemetry.bufferedFrom }
    var bufferedUntil: Double { telemetry.bufferedUntil }
    var bufferAheadSeconds: Double { telemetry.bufferAheadSeconds }
    var bufferingPercent: Int { telemetry.bufferingPercent }
    var cacheSpeedBytesPerSec: Double { telemetry.cacheSpeedBytesPerSec }
    var transcodeUntil: Double { telemetry.transcodeUntil }
    var transcodeSpeed: String { telemetry.transcodeSpeed }
    var speedHistoryMBps: [Double] { telemetry.speedHistoryMBps }
    var stats: PlayerStats { telemetry.stats }

    private var mpv: OpaquePointer?
    private var renderContext: OpaquePointer?
    private var glContext: CGLContextObj?
    private let mpvQueue = DispatchQueue(label: "com.lumina.mpv.events", qos: .userInitiated)
    private let renderLock = NSRecursiveLock()
    private weak var glLayer: MPVOpenGLLayer?
    private let callbackBox = MPVCallbackBox()
    private var wakeupCallbackBoxPtr: UnsafeMutableRawPointer?
    private var renderCallbackBoxPtr: UnsafeMutableRawPointer?
    private var seekSaveWorkItem: DispatchWorkItem?

    private var pendingURL: String?
    private var pendingStartPosition: Double = 0
    private var pendingSubtitles: [URL] = []
    private var pendingResumeAfterLoad: Double = 0
    private var appliedPreloadStart = false
    // Owned by mpvQueue. Quality switches and decoder retries must not unpause
    // the Mac while another device is playing the same item.
    private var pausedForCast = false
    private var activeURL: String?
    private var activeSubtitles: [URL] = []
    private var hasAutoRetriedSoftware = false

    // For live transcoded streams (/transcode/...?ss=offset), mpv reports time relative to `ss`
    private var timelineBaseOffset: Double = 0
    private var knownTotalDuration: Double = 0
    private var isTranscodedStream = false
    private(set) var activeItemId: UUID?

    private var isShuttingDown = false
    private var statsTimer: Timer?
    private var progressSaveCallback: ((Double, Double, Bool) -> Void)?
    private var transcodeFallbackCallback: ((Double) -> Void)?
    private var hasAutoRetriedTranscode = false
    private var lastSavedTime: Double = 0
    private var sleepAssertionID: IOPMAssertionID = 0
    private var isHoldingSleepAssertion = false
    private var idlePollTickCounter: Int = 0
    private let uiStateLock = NSLock()
    private var _isHUDVisible: Bool = true
    private var _isStatsHUDVisible: Bool = false
    private var _latestTimePos: Double = 0
    private var _lastPublishedTimePos: Double = -1

    /// Controls adaptive mpv property polling so hidden HUD/stats avoids waking CPU & SwiftUI 2×/sec.
    func updateHUDVisibility(hudVisible: Bool, statsVisible: Bool) {
        uiStateLock.lock()
        let becameVisible = (!_isHUDVisible && hudVisible) || (!_isStatsHUDVisible && statsVisible)
        _isHUDVisible = hudVisible
        _isStatsHUDVisible = statsVisible
        let syncedTime = _latestTimePos
        if becameVisible { _lastPublishedTimePos = syncedTime }
        uiStateLock.unlock()
        if becameVisible {
            DispatchQueue.main.async { [weak self] in
                if let self, syncedTime > 0 { self.telemetry.currentTime = syncedTime }
            }
            refreshStatsAndSaveProgress(forceImmediate: true)
        }
    }

    /// Flushes playback position immediately on pause/seek/sleep while keeping periodic saves low-frequency (25s).
    func flushPlaybackProgressIfNeeded(minDelta: Double = 2.0) {
        uiStateLock.lock()
        let exactPos = _latestTimePos
        uiStateLock.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let pos = max(self.currentTime, exactPos)
            guard self.duration > 5, pos > 1 else { return }
            if abs(pos - self.lastSavedTime) >= minDelta {
                self.lastSavedTime = pos
                self.progressSaveCallback?(pos, self.duration, false)
            }
        }
    }

    /// Lock-synchronized snapshot of the live `mpv` handle so `mpvQueue` closures and helpers
    /// never race `shutdown()` mutating `mpv` / `isShuttingDown` from the main thread.
    private func activeMPVHandle() -> OpaquePointer? {
        renderLock.lock()
        defer { renderLock.unlock() }
        return isShuttingDown ? nil : mpv
    }

    private func isShutdownFlagSet() -> Bool {
        renderLock.lock()
        defer { renderLock.unlock() }
        return isShuttingDown
    }

    var hasRenderContext: Bool {
        renderLock.lock()
        defer { renderLock.unlock() }
        return renderContext != nil
    }

    init() {
        setlocale(LC_NUMERIC, "C")
        callbackBox.bind(self)
        ActivePlayerRegistry.shared.register(self)
        setupMPV()
    }

    deinit {
        if let timer = statsTimer {
            if Thread.isMainThread {
                timer.invalidate()
            } else {
                DispatchQueue.main.async { timer.invalidate() }
            }
            statsTimer = nil
        }
        seekSaveWorkItem?.cancel()
        seekSaveWorkItem = nil
        shutdown()
    }

    private func setupMPV() {
        guard let handle = mpv_create() else {
            errorMessage = "播放引擎启动失败，请重启应用后重试"
            return
        }
        self.mpv = handle

        // Video & decoding defaults: auto-safe (VideoToolbox first, seamless CPU SW fallback!)
        setOption("vo", "libmpv")
        setOption("hwdec", decodeMode.mpvHwdecValue)
        setOption("hwdec-codecs", "all")
        setOption("vd-lavc-threads", "0")
        setOption("video-sync", "audio")
        setOption("keep-open", "yes")
        setOption("idle", "yes")
        setOption("osd-level", "0")

        // Smooth LAN/SMB HTTP Range streaming buffer; disable keep-alive & proxy for 127.0.0.1 bridge
        setOption("cache", "yes")
        setOption("cache-pause-initial", "no")
        setOption("cache-pause-wait", "1")
        setOption("video-timing-offset", "0")
        setOption("force-seekable", "yes")
        setOption("demuxer-max-bytes", bufferPreset.rawValue)
        setOption("demuxer-max-back-bytes", "100MiB")
        setOption("demuxer-readahead-secs", bufferPreset.readaheadSecs)
        setOption("network-timeout", "20")
        setOption("http-proxy", "")
        setOption("stream-lavf-o", "multiple_requests=0,reconnect=1,reconnect_delay_max=3")

        // Subtitle & Audio defaults (restored from UserDefaults, filtering out invalid "und")
        let defaults = UserDefaults.standard
        let subLanguage = defaults.string(forKey: "lumina.player.subtitleLanguage").flatMap { $0.lowercased() == "und" ? nil : $0 }
        let audioLanguage = defaults.string(forKey: "lumina.player.audioLanguage").flatMap { $0.lowercased() == "und" ? nil : $0 }
        setOption("slang", [subLanguage, "zh,chi,zho,chs,cht,sc,tc,en,eng"].compactMap { $0 }.joined(separator: ","))
        setOption("alang", [audioLanguage, "zh,chi,zho,en,eng,ja,jpn"].compactMap { $0 }.joined(separator: ","))
        setOption("sid", defaults.bool(forKey: "lumina.player.subtitlesOff") ? "no" : "auto")
        setOption("sub-auto", "fuzzy")
        setOption("sub-font", "PingFang SC")
        setOption("sub-font-size", "\(subFontSize)")
        setOption("sub-border-size", "2.5")
        setOption("sub-shadow-offset", "1.5")
        setOption("sub-margin-y", "36")
        setOption("audio-channels", "stereo")
        setOption("volume", String(format: "%.1f", volume))
        setOption("mute", isMuted ? "yes" : "no")
        setOption("speed", String(format: "%.2f", playbackSpeed))

        mpv_request_log_messages(handle, "warn")

        let initStatus = mpv_initialize(handle)
        if initStatus < 0 {
            errorMessage = "播放引擎初始化失败，请重启应用后重试"
            mpv_destroy(handle)
            self.mpv = nil
            return
        }

        // Observe key properties
        mpv_observe_property(handle, 1, "time-pos", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 2, "duration", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 3, "pause", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 4, "paused-for-cache", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 5, "eof-reached", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 6, "track-list/count", MPV_FORMAT_INT64)
        mpv_observe_property(handle, 7, "aid", MPV_FORMAT_INT64)
        mpv_observe_property(handle, 8, "sid", MPV_FORMAT_INT64)
        mpv_observe_property(handle, 9, "volume", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 10, "mute", MPV_FORMAT_FLAG)

        let rawWakeupCtx = Unmanaged.passRetained(callbackBox).toOpaque()
        wakeupCallbackBoxPtr = rawWakeupCtx
        mpv_set_wakeup_callback(handle, mpvEventWakeupCallback, rawWakeupCtx)

        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isShutdownFlagSet() else { return }
            self.statsTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                self?.refreshStatsAndSaveProgress()
            }
        }
    }

    func attach(layer: MPVOpenGLLayer) {
        self.glLayer = layer
        layer.controller = self
    }

    func attachRenderContext(cglContext: CGLContextObj) {
        renderLock.lock()
        guard let mpv, renderContext == nil, !isShuttingDown else {
            renderLock.unlock()
            return
        }

        CGLSetCurrentContext(cglContext)

        var initParams = mpv_opengl_init_params(
            get_proc_address: mpvGetGLProcAddress,
            get_proc_address_ctx: nil
        )
        var advancedControl: Int32 = 1

        let apiType = strdup(MPV_RENDER_API_TYPE_OPENGL)
        defer { free(apiType) }

        var newCtx: OpaquePointer?
        var status: Int32 = -1
        withUnsafeMutablePointer(to: &initParams) { initPtr in
            withUnsafeMutablePointer(to: &advancedControl) { advPtr in
                var params: [mpv_render_param] = [
                    mpv_render_param(type: MPV_RENDER_PARAM_API_TYPE, data: UnsafeMutableRawPointer(apiType)),
                    mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, data: UnsafeMutableRawPointer(initPtr)),
                    mpv_render_param(type: MPV_RENDER_PARAM_ADVANCED_CONTROL, data: UnsafeMutableRawPointer(advPtr)),
                    mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil)
                ]
                status = mpv_render_context_create(&newCtx, mpv, &params)
            }
        }

        var urlToLoad: String?
        var startPos: Double = 0
        var subsToLoad: [URL] = []

        if status >= 0, let newCtx {
            self.renderContext = newCtx
            self.glContext = cglContext
            urlToLoad = pendingURL
            startPos = pendingStartPosition
            subsToLoad = pendingSubtitles
            pendingURL = nil
            pendingSubtitles = []
        }
        renderLock.unlock()

        if status >= 0, let newCtx {
            let rawRenderCtx = Unmanaged.passRetained(callbackBox).toOpaque()
            renderLock.lock()
            if !isShuttingDown && renderContext == newCtx {
                renderCallbackBoxPtr = rawRenderCtx
                mpv_render_context_set_update_callback(newCtx, mpvRenderUpdateCallback, rawRenderCtx)
            } else {
                Unmanaged<MPVCallbackBox>.fromOpaque(rawRenderCtx).release()
            }
            renderLock.unlock()

            if let url = urlToLoad {
                mpvQueue.async { [weak self] in
                    self?.loadMediaInternal(url: url, startPosition: startPos, externalSubtitles: subsToLoad, resetTracks: true)
                }
            }
        } else {
            DispatchQueue.main.async {
                self.errorMessage = "视频画面渲染初始化失败，请重试"
            }
        }
    }

    func pollNeedsRenderUpdate(cglContext: CGLContextObj) -> Bool {
        renderLock.lock()
        defer { renderLock.unlock() }
        guard let renderContext, !isShuttingDown else { return false }
        // Required by libmpv when MPV_RENDER_PARAM_ADVANCED_CONTROL = 1: GL context MUST be current!
        CGLSetCurrentContext(cglContext)
        let flags = mpv_render_context_update(renderContext)
        return (flags & UInt64(MPV_RENDER_UPDATE_FRAME.rawValue)) != 0
    }

    func reportFrameSwap() {
        renderLock.lock()
        defer { renderLock.unlock() }
        guard let renderContext, !isShuttingDown else { return }
        mpv_render_context_report_swap(renderContext)
    }

    func renderFrame(fbo: GLint, width: Int32, height: Int32) {
        renderLock.lock()
        guard let renderContext, !isShuttingDown else {
            renderLock.unlock()
            return
        }
        _ = mpv_render_context_update(renderContext)

        var fboStruct = mpv_opengl_fbo(fbo: fbo, w: width, h: height, internal_format: 0)
        var flipY: Int32 = 1
        var blockForTargetTime: Int32 = 0

        withUnsafeMutablePointer(to: &fboStruct) { fboPtr in
            withUnsafeMutablePointer(to: &flipY) { flipPtr in
                withUnsafeMutablePointer(to: &blockForTargetTime) { blockPtr in
                    var params: [mpv_render_param] = [
                        mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_FBO, data: UnsafeMutableRawPointer(fboPtr)),
                        mpv_render_param(type: MPV_RENDER_PARAM_FLIP_Y, data: UnsafeMutableRawPointer(flipPtr)),
                        mpv_render_param(type: MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME, data: UnsafeMutableRawPointer(blockPtr)),
                        mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil)
                    ]
                    mpv_render_context_render(renderContext, &params)
                }
            }
        }
        renderLock.unlock()
    }

    func handleRenderUpdate() {
        glLayer?.triggerDraw()
    }

    // MARK: - Playback Controls

    func load(
        itemId: UUID? = nil,
        url: String,
        startPosition: Double = 0,
        isTranscoded: Bool = false,
        knownDuration: Double = 0,
        externalSubtitles: [URL] = [],
        onFallbackToCompatibleStream: ((Double) -> Void)? = nil,
        onSaveProgress: @escaping (Double, Double, Bool) -> Void
    ) {
        let isNewItem = (itemId != nil && itemId != self.activeItemId)
        self.activeItemId = itemId
        self.progressSaveCallback = onSaveProgress
        self.transcodeFallbackCallback = onFallbackToCompatibleStream
        self.lastSavedTime = startPosition
        self.activeURL = url
        self.activeSubtitles = externalSubtitles
        if !isTranscoded {
            self.hasAutoRetriedSoftware = false
            self.hasAutoRetriedTranscode = false
        }
        self.isTranscodedStream = isTranscoded
        self.timelineBaseOffset = isTranscoded ? max(0, startPosition) : 0
        self.knownTotalDuration = knownDuration
        uiStateLock.lock()
        _latestTimePos = max(0, startPosition)
        _lastPublishedTimePos = max(0, startPosition)
        uiStateLock.unlock()

        // For direct streams, seek cleanly AFTER MPV_EVENT_FILE_LOADED (much more reliable than pre-load `start`)
        let seekAfterLoad = isTranscoded ? 0 : max(0, startPosition)

        DispatchQueue.main.async {
            self.errorMessage = nil
            self.isBuffering = true
            self.telemetry.bufferingPercent = 0
            self.telemetry.bufferedFrom = max(0, startPosition)
            self.telemetry.bufferedUntil = max(0, startPosition)
            self.telemetry.bufferAheadSeconds = 0
            self.telemetry.transcodeUntil = isTranscoded ? max(0, startPosition) : 0
            self.telemetry.transcodeSpeed = ""
            self.reachedEOF = false
            self.telemetry.currentTime = max(0, startPosition)
            if knownDuration > 1 {
                self.duration = knownDuration
            }
        }

        if hasRenderContext {
            mpvQueue.async { [weak self] in
                self?.loadMediaInternal(url: url, startPosition: seekAfterLoad, externalSubtitles: externalSubtitles, resetTracks: isNewItem)
            }
        } else {
            renderLock.lock()
            pendingURL = url
            pendingStartPosition = seekAfterLoad
            pendingSubtitles = externalSubtitles
            renderLock.unlock()
        }
    }

    private func loadMediaInternal(url: String, startPosition: Double, externalSubtitles: [URL], resetTracks: Bool = false) {
        guard activeMPVHandle() != nil else { return }
        if resetTracks {
            // Reset manual numeric track pins when transitioning to a new episode/item so saved alang/slang applies.
            setProperty("aid", "auto")
            setProperty("sid", UserDefaults.standard.bool(forKey: "lumina.player.subtitlesOff") ? "no" : "auto")
        }
        pendingResumeAfterLoad = startPosition
        if isTranscodedStream {
            // Hard-cap rolling transcode RAM window: 384 MiB forward + 128 MiB backward = 512 MiB max
            // (holds ~2 min ahead + ~40s back even at 4K 25 Mbps, and caps at 180s for lower bitrates).
            // Kernel pipe backpressure automatically pauses ffmpeg once the window is full.
            setProperty("demuxer-readahead-secs", "180")
            setProperty("demuxer-max-bytes", "384MiB")
            setProperty("demuxer-max-back-bytes", "128MiB")
        } else {
            setProperty("demuxer-readahead-secs", bufferPreset.readaheadSecs)
            setProperty("demuxer-max-bytes", bufferPreset.rawValue)
            setProperty("demuxer-max-back-bytes", "128MiB")
        }
        if url.hasPrefix("http://") || url.hasPrefix("https://") {
            // Fast 1 MiB/0.5s for transcoded fMP4; 2 MiB/1.0s for standard LAN direct play;
            // keep 5 MiB/1.5s for transport streams (.ts/.m2ts) so late TrueHD/PGS tracks are never missed!
            let lowerPath = url.lowercased()
            if isTranscodedStream {
                setProperty("demuxer-lavf-probesize", "1048576")
                setProperty("demuxer-lavf-analyzeduration", "0.5")
            } else if lowerPath.contains(".m2ts") || lowerPath.contains(".ts") {
                setProperty("demuxer-lavf-probesize", "5000000")
                setProperty("demuxer-lavf-analyzeduration", "1.5")
            } else {
                setProperty("demuxer-lavf-probesize", "2097152")
                setProperty("demuxer-lavf-analyzeduration", "1.0")
            }
        } else {
            // libmpv rejects `demuxer-lavf-probesize=0` (must be >= 32); restore FFmpeg's 5 MB default for local files
            setProperty("demuxer-lavf-probesize", "5000000")
            setProperty("demuxer-lavf-analyzeduration", "0")
        }
        // Use pre-load `start` on Stage-1 direct-play resume when safely before EOF (skips buffering t=0 opening!),
        // while Stage-2 fallback retries cleanly from `start = 0` + post-load seek via `pendingResumeAfterLoad`.
        let usePreloadStart = !isTranscodedStream
            && !hasAutoRetriedSoftware
            && startPosition > 3
            && (knownTotalDuration <= 0 || startPosition < knownTotalDuration - 5)
        appliedPreloadStart = usePreloadStart
        setProperty("start", usePreloadStart ? String(format: "%.2f", startPosition) : "0")
        runCommand(["loadfile", url, "replace"])
        setFlagProperty("pause", pausedForCast)

        for subURL in externalSubtitles {
            runCommand(["sub-add", subURL.path, "auto"])
        }
    }

    func setDecodeMode(_ mode: DecodeMode) {
        DispatchQueue.main.async {
            self.decodeMode = mode
        }
        mpvQueue.async { [weak self] in
            guard let self, self.activeMPVHandle() != nil else { return }
            self.setProperty("hwdec", mode.mpvHwdecValue)
            self.setProperty("vd-lavc-threads", "0")
            if !self.isTranscodedStream && self.activeURL != nil {
                // Snap cleanly to nearest keyframe so HEVC/H264 doesn't drop P/B frames mid-GOP
                self.runCommand(["seek", "0", "relative+keyframes"])
            }
            print("[Player] Switched decode mode to \(mode.rawValue) (hwdec=\(mode.mpvHwdecValue))")
            fflush(stdout)
        }
    }

    func setBufferPreset(_ preset: BufferPreset) {
        DispatchQueue.main.async {
            self.bufferPreset = preset
        }
        mpvQueue.async { [weak self] in
            guard let self, self.activeMPVHandle() != nil else { return }
            self.setProperty("demuxer-max-bytes", preset.rawValue)
            self.setProperty("demuxer-readahead-secs", preset.readaheadSecs)
        }
    }

    func addSubtitleFile(url: URL) {
        mpvQueue.async { [weak self] in
            self?.runCommand(["sub-add", url.path, "select"])
        }
    }

    /// Update the writer without tearing down mpv or losing its buffered media.
    @MainActor
    func reclaimAfterCast(_ writer: @escaping (Double, Double, Bool) -> Void) {
        seekSaveWorkItem?.cancel()
        seekSaveWorkItem = nil
        progressSaveCallback = writer
        holdForCast(false)
    }

    func holdForCast(_ held: Bool) {
        mpvQueue.async { [weak self] in
            guard let self else { return }
            self.pausedForCast = held
            if held, self.activeMPVHandle() != nil { self.setFlagProperty("pause", true) }
        }
    }

    func setPaused(_ paused: Bool) {
        mpvQueue.async { [weak self] in
            guard let self, self.activeMPVHandle() != nil else { return }
            self.setFlagProperty("pause", paused)
        }
    }

    func togglePlayPause() {
        mpvQueue.async { [weak self] in
            guard let self, let mpv = self.activeMPVHandle() else { return }
            var eof: Int32 = 0
            mpv_get_property(mpv, "eof-reached", MPV_FORMAT_FLAG, &eof)
            if eof != 0 {
                self.runCommand(["seek", "0", "absolute"])
                self.setFlagProperty("pause", false)
            } else {
                self.runCommand(["cycle", "pause"])
            }
        }
    }

    /// Returns true if `absoluteSeconds` lies inside libmpv's in-memory demuxer cache window,
    /// allowing 0ms RAM-only seeking without restarting ffmpeg or writing to disk.
    func canSeekInRAMCache(to absoluteSeconds: Double) -> Bool {
        guard isTranscodedStream, bufferedUntil > bufferedFrom + 1.5 else { return false }
        return absoluteSeconds >= bufferedFrom && absoluteSeconds <= (bufferedUntil - 0.5)
    }

    func seek(to seconds: Double) {
        let clamped = max(0, duration > 0 ? min(seconds, duration) : seconds)
        uiStateLock.lock()
        _latestTimePos = clamped
        _lastPublishedTimePos = clamped
        uiStateLock.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.telemetry.currentTime = clamped
            // Debounce seek-triggered progress writes (1.5s) to avoid hammering SQLite during rapid scrubbing/arrow repeats
            self.seekSaveWorkItem?.cancel()
            let saveWork = DispatchWorkItem { [weak self] in
                guard let self, !self.isShutdownFlagSet() else { return }
                if self.duration > 5 && abs(clamped - self.lastSavedTime) >= 4 {
                    self.lastSavedTime = clamped
                    self.progressSaveCallback?(clamped, self.duration, false)
                }
            }
            self.seekSaveWorkItem = saveWork
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: saveWork)
        }
        if isTranscodedStream {
            guard canSeekInRAMCache(to: clamped) else { return }
            let streamRelative = max(0, clamped - timelineBaseOffset)
            mpvQueue.async { [weak self] in
                self?.runCommand(["seek", String(format: "%.2f", streamRelative), "absolute+keyframes"])
            }
            return
        }
        mpvQueue.async { [weak self] in
            self?.runCommand(["seek", String(format: "%.2f", clamped), "absolute+keyframes"])
        }
    }

    func seekRelative(_ delta: Double) {
        if isTranscodedStream {
            let target = currentTime + delta
            if canSeekInRAMCache(to: target) {
                seek(to: target)
            }
            return
        }
        mpvQueue.async { [weak self] in
            // Keyframe-snapped relative seek avoids decoding whole 4K GOPs and eliminates loading spinners
            self?.runCommand(["seek", String(format: "%.2f", delta), "relative+keyframes"])
        }
    }

    func setVolume(_ value: Double) {
        let clamped = min(max(value, 0), 150)
        UserDefaults.standard.set(clamped, forKey: "lumina.player.volume")
        DispatchQueue.main.async { self.volume = clamped }
        mpvQueue.async { [weak self] in
            guard let mpv = self?.activeMPVHandle() else { return }
            var v = clamped
            mpv_set_property(mpv, "volume", MPV_FORMAT_DOUBLE, &v)
        }
    }

    func toggleMute() {
        let nextMuted = !isMuted
        UserDefaults.standard.set(nextMuted, forKey: "lumina.player.muted")
        mpvQueue.async { [weak self] in
            self?.runCommand(["cycle", "mute"])
        }
    }

    func setSpeed(_ speed: Double) {
        UserDefaults.standard.set(speed, forKey: "lumina.player.speed")
        DispatchQueue.main.async { self.playbackSpeed = speed }
        mpvQueue.async { [weak self] in
            guard let mpv = self?.activeMPVHandle() else { return }
            var s = speed
            mpv_set_property(mpv, "speed", MPV_FORMAT_DOUBLE, &s)
        }
    }

    func updatePreferredLanguage(_ language: String, key: String) {
        let trimmed = language.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.lowercased() != "und" else { return }
        mpvQueue.async { [weak self] in
            guard let self else { return }
            if key == "subtitle" {
                self.setProperty("slang", "\(trimmed),zh,chi,zho,chs,cht,sc,tc,en,eng")
            } else if key == "audio" {
                self.setProperty("alang", "\(trimmed),zh,chi,zho,en,eng,ja,jpn")
            }
        }
    }

    func selectAudioTrack(_ id: Int) {
        DispatchQueue.main.async { self.selectedAudioId = id }
        mpvQueue.async { [weak self] in
            self?.setProperty("aid", id == 0 ? "no" : "\(id)")
        }
    }

    func selectSubtitleTrack(_ id: Int) {
        DispatchQueue.main.async { self.selectedSubId = id }
        mpvQueue.async { [weak self] in
            self?.setProperty("sid", id == 0 ? "no" : "\(id)")
        }
    }

    func setSubDelay(_ seconds: Double) {
        if Thread.isMainThread {
            self.subDelay = seconds
        } else {
            DispatchQueue.main.async { self.subDelay = seconds }
        }
        mpvQueue.async { [weak self] in
            guard let mpv = self?.activeMPVHandle() else { return }
            var val = seconds
            mpv_set_property(mpv, "sub-delay", MPV_FORMAT_DOUBLE, &val)
        }
    }

    func setSubFontSize(_ size: Int) {
        let clamped = min(max(size, 24), 76)
        UserDefaults.standard.set(clamped, forKey: "lumina.player.subFontSize")
        DispatchQueue.main.async { self.subFontSize = clamped }
        mpvQueue.async { [weak self] in
            self?.setProperty("sub-font-size", "\(clamped)")
        }
    }

    func shutdown(isTerminating: Bool = false, skipProgressFlush: Bool = false) {
        ActivePlayerRegistry.shared.unregister(self)

        renderLock.lock()
        if isShuttingDown {
            renderLock.unlock()
            return
        }
        isShuttingDown = true
        let rctx = renderContext
        renderContext = nil
        let ctxGL = glContext
        glContext = nil
        let renderPtr = renderCallbackBoxPtr
        renderCallbackBoxPtr = nil
        let mpvHandle = mpv
        mpv = nil
        let wakeupPtr = wakeupCallbackBoxPtr
        wakeupCallbackBoxPtr = nil
        renderLock.unlock()

        // Stop CVDisplayLink immediately on teardown so CAOpenGLLayer stops polling canDraw
        glLayer?.setPlaybackActive(false)

        // Neutralize all C callbacks immediately so no in-flight libmpv thread can touch `self`
        callbackBox.clear()

        if let timer = statsTimer {
            if Thread.isMainThread {
                timer.invalidate()
            } else {
                DispatchQueue.main.async { timer.invalidate() }
            }
            statsTimer = nil
        }
        seekSaveWorkItem?.cancel()
        seekSaveWorkItem = nil

        if !skipProgressFlush {
            uiStateLock.lock()
            let finalPos = max(telemetry.currentTime, _latestTimePos)
            uiStateLock.unlock()
            if finalPos > 2 && duration > 5 {
                progressSaveCallback?(finalPos, duration, isTerminating)
            }
        }
        progressSaveCallback = nil
        transcodeFallbackCallback = nil
        releaseSleepAssertion()

        if let mpvHandle {
            mpv_set_wakeup_callback(mpvHandle, nil, nil)
        }
        if let rctx {
            mpv_render_context_set_update_callback(rctx, nil, nil)
            if let ctxGL {
                CGLSetCurrentContext(ctxGL)
            }
            mpv_render_context_free(rctx)
        }
        if let renderPtr {
            Unmanaged<MPVCallbackBox>.fromOpaque(renderPtr).release()
        }

        // Destroy mpv strictly on `mpvQueue` so it serializes AFTER any in-flight `mpv_wait_event`
        // (eliminating UAF crashes) and NEVER blocks the main UI thread for up to 20s on stalled sockets!
        if let mpvHandle {
            mpvQueue.async {
                mpv_terminate_destroy(mpvHandle)
                if let wakeupPtr {
                    Unmanaged<MPVCallbackBox>.fromOpaque(wakeupPtr).release()
                }
            }
        } else if let wakeupPtr {
            Unmanaged<MPVCallbackBox>.fromOpaque(wakeupPtr).release()
        }
    }

    // MARK: - Event Handling & Track Discovery

    func handleEventWakeup() {
        mpvQueue.async { [weak self] in
            self?.drainEvents()
        }
    }

    private func drainEvents() {
        renderLock.lock()
        let handle = self.mpv
        let shuttingDown = self.isShuttingDown
        renderLock.unlock()
        guard let mpv = handle, !shuttingDown else { return }
        while true {
            guard let eventPtr = mpv_wait_event(mpv, 0) else { break }
            let event = eventPtr.pointee
            if event.event_id == MPV_EVENT_NONE { break }

            switch event.event_id {
            case MPV_EVENT_LOG_MESSAGE:
                if let log = event.data?.assumingMemoryBound(to: mpv_event_log_message.self).pointee {
                    let prefix = String(cString: log.prefix)
                    let text = String(cString: log.text).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        print("[mpv/\(prefix)] \(text)")
                        fflush(stdout)
                    }
                }

            case MPV_EVENT_PROPERTY_CHANGE:
                guard let prop = event.data?.assumingMemoryBound(to: mpv_event_property.self).pointee else { continue }
                let name = String(cString: prop.name)
                handlePropertyChange(name: name, prop: prop)

            case MPV_EVENT_FILE_LOADED:
                refreshTrackList()
                // Only issue post-load seek if pre-load `start` was not applied (avoids double-seek & preserves fallback resume)
                if pendingResumeAfterLoad > 0 {
                    let resumeTarget = pendingResumeAfterLoad
                    pendingResumeAfterLoad = 0
                    if !appliedPreloadStart {
                        runCommand(["seek", String(format: "%.2f", resumeTarget), resumeTarget <= 3 ? "absolute+exact" : "absolute+keyframes"])
                    }
                }
                appliedPreloadStart = false
                DispatchQueue.main.async {
                    self.isBuffering = false
                }

            case MPV_EVENT_END_FILE:
                if let endInfo = event.data?.assumingMemoryBound(to: mpv_event_end_file.self).pointee,
                   endInfo.reason == MPV_END_FILE_REASON_ERROR {
                    let errText = String(cString: mpv_error_string(endInfo.error))

                    // Silent Stage 2 fallback: retry once in CPU software decode without bothering the user
                    if !hasAutoRetriedSoftware, !isTranscodedStream, decodeMode != .software, let retryURL = activeURL {
                        hasAutoRetriedSoftware = true
                        print("[Player] Silent fallback stage 2 (CPU SW decode) after: \(errText)")
                        fflush(stdout)
                        setProperty("hwdec", "no")
                        setProperty("vd-lavc-threads", "0")
                        DispatchQueue.main.async {
                            self.decodeMode = .software
                            self.isBuffering = true
                        }
                        loadMediaInternal(url: retryURL, startPosition: pendingResumeAfterLoad, externalSubtitles: activeSubtitles)
                        continue
                    }

                    // Silent Stage 3 fallback: automatically switch to compatible 1080p H.264/AAC local stream
                    if !hasAutoRetriedTranscode, !isTranscodedStream, let fallback = transcodeFallbackCallback {
                        hasAutoRetriedTranscode = true
                        let resumePos = pendingResumeAfterLoad > 0 ? pendingResumeAfterLoad : currentTime
                        print("[Player] Silent fallback stage 3 (compatible local stream) after: \(errText)")
                        fflush(stdout)
                        DispatchQueue.main.async {
                            self.isBuffering = true
                            fallback(resumePos)
                        }
                        continue
                    }

                    releaseSleepAssertion()
                    let friendlyErr: String = {
                        let lower = errText.lowercased()
                        if lower.contains("unrecognized") || lower.contains("format") || lower.contains("invalid data") {
                            return "无法解析该视频文件：文件可能尚未下载完成或已损坏"
                        }
                        if lower.contains("loading failed") || lower.contains("eof") {
                            return "视频加载失败：请检查 NAS 是否在线，或确认该文件已下载完成"
                        }
                        return "视频加载失败，请检查网络连接或确认 NAS 在线"
                    }()
                    DispatchQueue.main.async {
                        self.isBuffering = false
                        self.errorMessage = friendlyErr
                    }
                }

            default:
                break
            }
        }
    }

    private func handlePropertyChange(name: String, prop: mpv_event_property) {
        switch name {
        case "time-pos":
            if prop.format == MPV_FORMAT_DOUBLE, let val = prop.data?.assumingMemoryBound(to: Double.self).pointee {
                let effective = timelineBaseOffset + val
                // Publish telemetry.currentTime at 4 Hz ONLY when HUD or stats panel is visible (0 SwiftUI redraws while immersed!)
                uiStateLock.lock()
                _latestTimePos = effective
                let shouldPublish = (_isHUDVisible || _isStatsHUDVisible) && abs(effective - _lastPublishedTimePos) >= 0.25
                if shouldPublish {
                    _lastPublishedTimePos = effective
                }
                uiStateLock.unlock()
                if shouldPublish {
                    DispatchQueue.main.async { self.telemetry.currentTime = effective }
                }
            }
        case "duration":
            if prop.format == MPV_FORMAT_DOUBLE, let val = prop.data?.assumingMemoryBound(to: Double.self).pointee {
                if !isTranscodedStream && val > 1 {
                    DispatchQueue.main.async { self.duration = val }
                } else if knownTotalDuration > 1 {
                    DispatchQueue.main.async { self.duration = self.knownTotalDuration }
                }
            }
        case "pause":
            if prop.format == MPV_FORMAT_FLAG, let val = prop.data?.assumingMemoryBound(to: Int32.self).pointee {
                let playing = (val == 0)
                if playing {
                    acquireSleepAssertion()
                } else {
                    releaseSleepAssertion()
                    if !pausedForCast { flushPlaybackProgressIfNeeded(minDelta: 1.5) }
                }
                glLayer?.setPlaybackActive(playing)
                DispatchQueue.main.async { self.isPlaying = playing }
            }
        case "paused-for-cache":
            if prop.format == MPV_FORMAT_FLAG, let val = prop.data?.assumingMemoryBound(to: Int32.self).pointee {
                DispatchQueue.main.async { self.isBuffering = (val != 0) }
            }
        case "eof-reached":
            if prop.format == MPV_FORMAT_FLAG, let val = prop.data?.assumingMemoryBound(to: Int32.self).pointee {
                DispatchQueue.main.async { self.reachedEOF = (val != 0) }
            }
        case "track-list/count":
            refreshTrackList()
        case "aid":
            if prop.format == MPV_FORMAT_INT64, let val = prop.data?.assumingMemoryBound(to: Int64.self).pointee {
                DispatchQueue.main.async { self.selectedAudioId = Int(val) }
            }
        case "sid":
            if prop.format == MPV_FORMAT_INT64, let val = prop.data?.assumingMemoryBound(to: Int64.self).pointee {
                DispatchQueue.main.async { self.selectedSubId = Int(val) }
            } else if prop.format == MPV_FORMAT_NONE {
                DispatchQueue.main.async { self.selectedSubId = 0 }
            }
        case "volume":
            if prop.format == MPV_FORMAT_DOUBLE, let val = prop.data?.assumingMemoryBound(to: Double.self).pointee {
                DispatchQueue.main.async { self.volume = val }
            }
        case "mute":
            if prop.format == MPV_FORMAT_FLAG, let val = prop.data?.assumingMemoryBound(to: Int32.self).pointee {
                DispatchQueue.main.async { self.isMuted = (val != 0) }
            }
        default:
            break
        }
    }

    private func refreshTrackList() {
        guard let mpv = activeMPVHandle() else { return }
        var count: Int64 = 0
        guard mpv_get_property(mpv, "track-list/count", MPV_FORMAT_INT64, &count) >= 0 else { return }

        var audio: [PlayerTrack] = []
        var subs: [PlayerTrack] = []

        for i in 0..<Int(count) {
            guard let type = getStringProperty("track-list/\(i)/type") else { continue }
            guard type == "audio" || type == "sub" else { continue }
            var idVal: Int64 = 0
            mpv_get_property(mpv, "track-list/\(i)/id", MPV_FORMAT_INT64, &idVal)
            let title = getStringProperty("track-list/\(i)/title") ?? ""
            let lang = getStringProperty("track-list/\(i)/lang")
            let codec = getStringProperty("track-list/\(i)/codec")
            var extFlag: Int32 = 0
            mpv_get_property(mpv, "track-list/\(i)/external", MPV_FORMAT_FLAG, &extFlag)

            let track = PlayerTrack(
                id: Int(idVal),
                type: type,
                title: title,
                lang: lang,
                codec: codec,
                isExternal: extFlag != 0
            )
            if type == "audio" {
                audio.append(track)
            } else {
                subs.append(track)
            }
        }

        var aid: Int64 = 0
        var sid: Int64 = 0
        let hasAid = mpv_get_property(mpv, "aid", MPV_FORMAT_INT64, &aid) >= 0
        let hasSid = mpv_get_property(mpv, "sid", MPV_FORMAT_INT64, &sid) >= 0

        DispatchQueue.main.async {
            self.audioTracks = audio
            self.subtitleTracks = subs
            if hasAid { self.selectedAudioId = Int(aid) }
            self.selectedSubId = hasSid ? Int(sid) : 0
        }
    }

    private func refreshStatsAndSaveProgress(forceImmediate: Bool = false) {
        uiStateLock.lock()
        let hudVisible = _isHUDVisible
        let statsVisible = _isStatsHUDVisible
        uiStateLock.unlock()

        // When user is immersed in playback (HUD hidden, stats closed, not buffering),
        // skip all 18 libmpv property polls & SwiftUI redraws; only check 10s progress flush every 2.5s!
        if !forceImmediate && !statsVisible && !hudVisible && !isBuffering {
            idlePollTickCounter += 1
            if idlePollTickCounter >= 5 {
                idlePollTickCounter = 0
                if duration > 5 && abs(currentTime - lastSavedTime) >= 10 {
                    lastSavedTime = currentTime
                    progressSaveCallback?(currentTime, duration, false)
                }
            }
            return
        }
        idlePollTickCounter = 0

        mpvQueue.async { [weak self] in
            guard let self, let mpv = self.activeMPVHandle() else { return }

            var cacheSec: Double = 0
            mpv_get_property(mpv, "demuxer-cache-duration", MPV_FORMAT_DOUBLE, &cacheSec)
            var cacheEndTime: Double = 0
            let hasCacheEnd = mpv_get_property(mpv, "demuxer-cache-time", MPV_FORMAT_DOUBLE, &cacheEndTime) >= 0
            var mpvCacheSpeed: Int64 = 0
            mpv_get_property(mpv, "cache-speed", MPV_FORMAT_INT64, &mpvCacheSpeed)
            var bufPct: Int64 = 0
            mpv_get_property(mpv, "cache-buffering-state", MPV_FORMAT_INT64, &bufPct)

            let bridgeSpeed = SMBStreamingServer.shared.currentTransferBytesPerSec()
            let effectiveSpeed = max(Double(mpvCacheSpeed), bridgeSpeed)

            let tcTelemetry = self.isTranscodedStream
                ? self.activeItemId.flatMap { SMBStreamingServer.shared.latestTranscodeTelemetry(for: $0) }
                : nil

            let effectiveBufferedUntil: Double
            var rangeStart: Double = 0
            var rangeEnd: Double = 0
            let hasRangeStart = mpv_get_property(mpv, "demuxer-cache-state/seekable-ranges/0/start", MPV_FORMAT_DOUBLE, &rangeStart) >= 0
            let hasRangeEnd = mpv_get_property(mpv, "demuxer-cache-state/seekable-ranges/0/end", MPV_FORMAT_DOUBLE, &rangeEnd) >= 0

            let effectiveBufferedFrom: Double
            if hasRangeStart && hasRangeEnd && rangeEnd > rangeStart {
                effectiveBufferedFrom = self.timelineBaseOffset + max(0, rangeStart)
                effectiveBufferedUntil = self.timelineBaseOffset + rangeEnd
            } else if hasCacheEnd && cacheEndTime > 0 {
                effectiveBufferedFrom = self.isTranscodedStream ? self.timelineBaseOffset : max(0, self.currentTime - 10)
                effectiveBufferedUntil = self.timelineBaseOffset + cacheEndTime
            } else {
                effectiveBufferedFrom = self.isTranscodedStream ? self.timelineBaseOffset : self.currentTime
                effectiveBufferedUntil = self.currentTime + max(0, cacheSec)
            }

            let effectiveTranscodeUntil = max(effectiveBufferedUntil, tcTelemetry?.transcodedUntil ?? 0)
            let effectiveTranscodeSpeed = tcTelemetry?.speed ?? ""

            // Only query the 12 heavy video/audio diagnostic properties when the stats panel is open!
            var newStats: PlayerStats? = nil
            if statsVisible {
                let container = (self.getStringProperty("file-format") ?? "-").uppercased()
                let vCodec = self.getStringProperty("video-codec") ?? "-"
                let rawHwdec = self.getStringProperty("hwdec-current") ?? ""
                let hwdecLabel = (rawHwdec.isEmpty || rawHwdec == "no") ? "CPU 软解" : rawHwdec
                var w: Int64 = 0
                var h: Int64 = 0
                mpv_get_property(mpv, "width", MPV_FORMAT_INT64, &w)
                mpv_get_property(mpv, "height", MPV_FORMAT_INT64, &h)
                var fpsVal: Double = 0
                mpv_get_property(mpv, "estimated-vf-fps", MPV_FORMAT_DOUBLE, &fpsVal)
                let pixFmt = self.getStringProperty("video-params/pixelformat") ?? "-"
                let gamma = self.getStringProperty("video-params/gamma") ?? "SDR"
                var droppedVO: Int64 = 0
                var droppedDec: Int64 = 0
                mpv_get_property(mpv, "frame-drop-count", MPV_FORMAT_INT64, &droppedVO)
                mpv_get_property(mpv, "decoder-frame-drop-count", MPV_FORMAT_INT64, &droppedDec)
                var vBitrate: Double = 0
                mpv_get_property(mpv, "video-bitrate", MPV_FORMAT_DOUBLE, &vBitrate)
                let aCodec = self.getStringProperty("audio-codec-name") ?? "-"
                var aCh: Int64 = 0
                mpv_get_property(mpv, "audio-params/channel-count", MPV_FORMAT_INT64, &aCh)
                var aRate: Int64 = 0
                mpv_get_property(mpv, "audio-params/samplerate", MPV_FORMAT_INT64, &aRate)

                let bitrateStr: String
                if vBitrate >= 1_000_000 {
                    bitrateStr = String(format: "%.1f Mbps", vBitrate / 1_000_000)
                } else if vBitrate > 1_000 {
                    bitrateStr = String(format: "%.0f kbps", vBitrate / 1_000)
                } else if let tcBr = tcTelemetry?.bitrate, !tcBr.isEmpty {
                    bitrateStr = tcBr
                } else {
                    bitrateStr = "-"
                }

                newStats = PlayerStats(
                    containerFormat: container,
                    videoCodec: vCodec,
                    hwdecCurrent: hwdecLabel,
                    resolution: (w > 0 && h > 0) ? "\(w)×\(h)" : "-",
                    fps: fpsVal > 0 ? String(format: "%.1f fps", fpsVal) : "-",
                    pixelFormat: pixFmt,
                    colorGamma: gamma.uppercased(),
                    videoBitrate: bitrateStr,
                    droppedFrames: Int(max(0, droppedVO) + max(0, droppedDec)),
                    audioCodec: aCodec.uppercased(),
                    audioChannels: aCh > 0 ? "\(aCh) 声道" : "-",
                    audioSampleRate: aRate > 0 ? String(format: "%.1f kHz", Double(aRate) / 1000.0) : "-",
                    cacheSeconds: cacheSec
                )
            }

            let mbpsSample = effectiveSpeed / (1024.0 * 1024.0)

            DispatchQueue.main.async {
                let t = self.telemetry
                if let newStats {
                    t.stats = newStats
                    t.speedHistoryMBps.append(mbpsSample)
                    if t.speedHistoryMBps.count > 28 {
                        t.speedHistoryMBps.removeFirst(t.speedHistoryMBps.count - 28)
                    }
                }
                if abs(t.bufferedFrom - effectiveBufferedFrom) >= 0.25 { t.bufferedFrom = effectiveBufferedFrom }
                if abs(t.bufferedUntil - effectiveBufferedUntil) >= 0.25 { t.bufferedUntil = effectiveBufferedUntil }
                let newAhead = max(0, cacheSec)
                if abs(t.bufferAheadSeconds - newAhead) >= 0.25 { t.bufferAheadSeconds = newAhead }
                let newPct = Int(min(max(bufPct, 0), 100))
                if t.bufferingPercent != newPct { t.bufferingPercent = newPct }
                if abs(t.cacheSpeedBytesPerSec - effectiveSpeed) >= 4096 || (effectiveSpeed == 0 && t.cacheSpeedBytesPerSec != 0) {
                    t.cacheSpeedBytesPerSec = effectiveSpeed
                }
                let newTcUntil = self.isTranscodedStream ? effectiveTranscodeUntil : 0
                if abs(t.transcodeUntil - newTcUntil) >= 0.25 { t.transcodeUntil = newTcUntil }
                let newTcSpeed = self.isTranscodedStream ? effectiveTranscodeSpeed : ""
                if t.transcodeSpeed != newTcSpeed { t.transcodeSpeed = newTcSpeed }
                let livePos = self.currentTime
                if self.duration > 5 && abs(livePos - self.lastSavedTime) >= 10 {
                    self.lastSavedTime = livePos
                    self.progressSaveCallback?(livePos, self.duration, false)
                }
            }
        }
    }

    // MARK: - Power Management (Prevent Display Sleep While Playing)

    private func acquireSleepAssertion() {
        guard !isHoldingSleepAssertion else { return }
        let reason = "Lumina video playback in progress" as CFString
        let status = IOPMAssertionCreateWithName(
            kIOPMAssertionTypeNoDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason,
            &sleepAssertionID
        )
        if status == kIOReturnSuccess {
            isHoldingSleepAssertion = true
        }
    }

    private func releaseSleepAssertion() {
        guard isHoldingSleepAssertion else { return }
        IOPMAssertionRelease(sleepAssertionID)
        sleepAssertionID = 0
        isHoldingSleepAssertion = false
    }

    // MARK: - Low-level libmpv helpers

    private func setOption(_ name: String, _ value: String) {
        guard let mpv = activeMPVHandle() else { return }
        mpv_set_option_string(mpv, name, value)
    }

    private func setProperty(_ name: String, _ value: String) {
        guard let mpv = activeMPVHandle() else { return }
        mpv_set_property_string(mpv, name, value)
    }

    private func setFlagProperty(_ name: String, _ value: Bool) {
        guard let mpv = activeMPVHandle() else { return }
        var flag: Int32 = value ? 1 : 0
        mpv_set_property(mpv, name, MPV_FORMAT_FLAG, &flag)
    }

    private func getStringProperty(_ name: String) -> String? {
        guard let mpv = activeMPVHandle() else { return nil }
        guard let ptr = mpv_get_property_string(mpv, name) else { return nil }
        defer { mpv_free(ptr) }
        return String(cString: ptr)
    }

    private func runCommand(_ args: [String]) {
        guard let mpv = activeMPVHandle() else { return }
        var cArgs: [UnsafePointer<CChar>?] = args.map { UnsafePointer(strdup($0)) }
        cArgs.append(nil)
        defer {
            for ptr in cArgs where ptr != nil {
                free(UnsafeMutablePointer(mutating: ptr))
            }
        }
        cArgs.withUnsafeMutableBufferPointer { buf in
            _ = mpv_command(mpv, buf.baseAddress)
        }
    }
}

struct MPVVideoView: NSViewRepresentable {
    let controller: MPVPlayerController

    func makeNSView(context: Context) -> MPVContainerNSView {
        let view = MPVContainerNSView()
        controller.attach(layer: view.mpvLayer)
        return view
    }

    func updateNSView(_ nsView: MPVContainerNSView, context: Context) {
        if let scale = nsView.window?.backingScaleFactor {
            nsView.mpvLayer.contentsScale = scale
        }
    }
}
