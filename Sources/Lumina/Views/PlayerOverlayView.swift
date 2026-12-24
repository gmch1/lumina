import SwiftUI
import AppKit

struct PlayerOverlayView: View {
    @EnvironmentObject private var library: LibraryManager

    let item: MediaItem
    let startFromZero: Bool
    let onClose: () -> Void
    let onPlayNext: (MediaItem) -> Void
    var onPlayerReady: ((MPVPlayerController) -> Void)? = nil

    @StateObject private var player = MPVPlayerController()
    @State private var selectedQuality: PlaybackQuality = .original
    @State private var detectedNeedsTimelineFix: Bool = false
    @State private var detectedTimelineIssue: String?
    @State private var cachedExternalSubtitles: [URL] = []

    private var effectiveNeedsTimelineFix: Bool {
        item.needsTimelineFix || detectedNeedsTimelineFix
    }

    private func isQualitySelected(_ q: PlaybackQuality) -> Bool {
        if q == .original && selectedQuality == .timelineFix { return true }
        return selectedQuality == q
    }

    @State private var showHUD = true
    @State private var showStats = false
    @State private var showSubtitleSearchSheet = false
    @State private var isDraggingScrubber = false
    @State private var dragProgress: Double = 0
    @State private var hoverScrubRatio: Double? = nil
    @State private var hoverPreviewImage: NSImage? = nil
    @State private var hoverPreviewBucket: Int = -1
    @State private var hoverRequestedBucket: Int = -1
    @State private var lastHoverDispatchAt: Date = .distantPast
    @State private var hoverPreviewWorkItem: DispatchWorkItem?
    @State private var seekBlurPreviewImage: NSImage? = nil
    @State private var hideHUDWorkItem: DispatchWorkItem?
    @State private var osdText: String?
    @State private var osdWorkItem: DispatchWorkItem?
    @State private var debouncedSeekWorkItem: DispatchWorkItem?
    @State private var pendingDebouncedSeekTarget: Double?
    @State private var upNextCountdown: Int?
    @State private var upNextTimer: Timer?
    @State private var upNextDismissed = false
    @State private var keyMonitor: Any?
    @State private var mouseMonitor: Any?

    private let speeds: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // Hardware/Software decoded libmpv video canvas with YouTube/Jellyfin right-click menu
            MPVVideoView(controller: player)
                .ignoresSafeArea()
                .onTapGesture(count: 2) {
                    toggleFullscreen()
                }
                .onTapGesture(count: 1) {
                    player.togglePlayPause()
                    revealHUD()
                }
                .contextMenu {
                    Button {
                        withAnimation(.easeOut(duration: 0.18)) {
                            showStats.toggle()
                        }
                    } label: {
                        Label(
                            showStats ? "隐藏播放统计信息" : "显示播放统计信息",
                            systemImage: "waveform.path.ecg"
                        )
                    }

                    Button {
                        copyStatsToClipboard()
                    } label: {
                        Label("复制播放诊断信息", systemImage: "doc.on.doc")
                    }

                    Divider()

                    Button {
                        player.togglePlayPause()
                    } label: {
                        Label(player.isPlaying ? "暂停" : "播放", systemImage: player.isPlaying ? "pause" : "play")
                    }

                    Menu("画质与码率（\(selectedQuality.shortBadge)）") {
                        ForEach(PlaybackQuality.userSelectableCases) { q in
                            Button {
                                switchQuality(q)
                            } label: {
                                HStack {
                                    Text(q == .original && effectiveNeedsTimelineFix ? "原画（流畅优化）" : q.label)
                                    if isQualitySelected(q) { Image(systemName: "checkmark") }
                                }
                            }
                        }
                    }

                    Menu("解码方式（\(player.decodeMode.shortLabel)）") {
                        ForEach(DecodeMode.allCases) { mode in
                            Button {
                                player.setDecodeMode(mode)
                            } label: {
                                HStack {
                                    Text(mode.label)
                                    if player.decodeMode == mode { Image(systemName: "checkmark") }
                                }
                            }
                        }
                    }

                    Menu("播放倍速（\(String(format: "%.2gx", player.playbackSpeed))）") {
                        ForEach(speeds, id: \.self) { spd in
                            Button {
                                player.setSpeed(spd)
                            } label: {
                                HStack {
                                    Text(String(format: "%.2gx", spd))
                                    if abs(player.playbackSpeed - spd) < 0.01 { Image(systemName: "checkmark") }
                                }
                            }
                        }
                    }

                    if !player.audioTracks.isEmpty {
                        Menu("音轨") {
                            ForEach(player.audioTracks) { track in
                                Button {
                                    player.selectAudioTrack(track.id)
                                } label: {
                                    HStack {
                                        Text(track.displayName)
                                        if track.id == player.selectedAudioId { Image(systemName: "checkmark") }
                                    }
                                }
                            }
                        }
                    }

                    Menu("字幕") {
                        Button("关闭字幕") { player.selectSubtitleTrack(0) }
                        if !player.subtitleTracks.isEmpty { Divider() }
                        ForEach(player.subtitleTracks) { track in
                            Button {
                                player.selectSubtitleTrack(track.id)
                            } label: {
                                HStack {
                                    Text(track.displayName)
                                    if track.id == player.selectedSubId { Image(systemName: "checkmark") }
                                }
                            }
                        }
                        Divider()
                        if allowsOnlineSubtitles {
                            Button("搜索在线字幕...") { showSubtitleSearchSheet = true }
                        }
                        Button("导入本地外挂字幕 / ZIP...") { pickLocalSubtitle() }
                    }

                    Divider()

                    Button {
                        toggleFullscreen()
                    } label: {
                        Label("切换全屏", systemImage: "arrow.up.left.and.arrow.down.right")
                    }
                }

            // Blur-to-sharp keyframe transition backdrop during out-of-buffer transcoded seeks
            if let blurImg = seekBlurPreviewImage, (player.isBuffering || pendingDebouncedSeekTarget != nil) {
                Image(nsImage: blurImg)
                    .resizable()
                    .scaledToFit()
                    .blur(radius: 7)
                    .overlay(Color.black.opacity(0.18))
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .transition(.opacity.animation(.easeOut(duration: 0.22)))
            }

            // Buffering / loading indicator with live speed, percentage, and transcode speed
            if player.isBuffering && player.errorMessage == nil && seekBlurPreviewImage == nil {
                VStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.large)
                        .tint(.white)
                    Text(bufferingHeadline)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.white.opacity(0.95))
                    if let sub = bufferingSubline {
                        Text(sub)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.72))
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 18)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(.white.opacity(0.15), lineWidth: 0.8))
            }

            // Lightweight Apple TV OSD feedback pill (volume, seek, play/pause)
            if let osdText {
                Text(osdText)
                    .font(.system(size: 16, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().stroke(.white.opacity(0.2), lineWidth: 0.8))
                    .shadow(color: .black.opacity(0.45), radius: 14)
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
                    .allowsHitTesting(false)
            }

            // Clean, jargon-free error overlay (only appears after all 3 silent auto-fallbacks fail)
            if let err = player.errorMessage {
                VStack(spacing: 16) {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.system(size: 32, weight: .medium))
                        .foregroundStyle(.white.opacity(0.85))
                    Text(err)
                        .font(.callout)
                        .foregroundStyle(.white.opacity(0.9))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 320)
                    HStack(spacing: 12) {
                        Button("重试") {
                            selectedQuality = .original
                            player.setDecodeMode(.auto)
                            reloadStream(at: player.currentTime, quality: .original)
                        }
                        .buttonStyle(.borderedProminent)

                        Button("返回", action: closePlayer)
                            .buttonStyle(.bordered)
                    }
                }
                .padding(26)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(.white.opacity(0.16), lineWidth: 0.8))
            }

            // Apple TV "Up Next" auto-play countdown card when episode finishes
            if let countdown = upNextCountdown,
               !upNextDismissed,
               let nextEp = library.nextEpisode(after: item) {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        upNextCard(nextEp: nextEp, countdown: countdown)
                            .padding(.trailing, 32)
                            .padding(.bottom, showHUD ? 130 : 32)
                    }
                }
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }

            // Interactive Jellyfin / YouTube "Stats for Nerds" overlay (right-click or press I)
            if showStats {
                VStack {
                    HStack {
                        statsPanel
                        Spacer()
                    }
                    .padding(.top, 74)
                    .padding(.leading, 26)
                    Spacer()
                }
                .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .topLeading)))
            }

            // Apple TV floating frosted-glass HUD
            if showHUD {
                VStack {
                    topHUD
                    Spacer()
                    bottomHUD
                }
                .transition(.opacity.animation(.easeInOut(duration: 0.2)))
            }
        }
        .sheet(isPresented: $showSubtitleSearchSheet) {
            SubtitleSearchSheet(item: item) { installedURL in
                cachedExternalSubtitles.append(installedURL)
                player.addSubtitleFile(url: installedURL)
                showOSD("已挂载新字幕")
            }
            .environmentObject(library)
        }
        .onAppear {
            onPlayerReady?(player)
            startPlayback()
            installMonitors()
            revealHUD()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in
            if player.isPlaying {
                player.pause()
            }
        }
        .onChange(of: item.id) { _, _ in
            selectedQuality = item.needsTimelineFix ? .timelineFix : .original
            cancelUpNext()
            upNextDismissed = false
            startPlayback()
            revealHUD()
        }
        .onChange(of: player.isBuffering) { _, buffering in
            if !buffering && pendingDebouncedSeekTarget == nil {
                withAnimation(.easeOut(duration: 0.2)) {
                    seekBlurPreviewImage = nil
                }
            }
        }
        .onChange(of: player.reachedEOF) { _, reached in
            if reached, !upNextDismissed, library.nextEpisode(after: item) != nil {
                startUpNextCountdown()
            } else if !reached {
                cancelUpNext()
            }
        }
        .onDisappear {
            cancelUpNext()
            debouncedSeekWorkItem?.cancel()
            hoverPreviewWorkItem?.cancel()
            NSCursor.setHiddenUntilMouseMoves(false)
            removeMonitors()
            player.shutdown()
        }
    }

    // MARK: - Top HUD

    private var topHUD: some View {
        HStack(spacing: 12) {
            Button(action: closePlayer) {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.left")
                        .font(.callout.weight(.semibold))
                    Text("媒体库")
                        .font(.callout.weight(.medium))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(.white.opacity(0.18), lineWidth: 0.8))
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    if let ep = item.displayEpisodeCode {
                        Text(ep).fontWeight(.semibold)
                    }
                    ForEach(item.technicalBadges, id: \.self) { badge in
                        Text(badge)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 4))
                    }
                }
                .font(.caption)
                .foregroundStyle(.white.opacity(0.78))
            }

            Spacer()

            // Quality / Bitrate & Hardware/Software Decode Menu
            Menu {
                Section("画质") {
                    ForEach(PlaybackQuality.userSelectableCases) { q in
                        Button {
                            switchQuality(q)
                        } label: {
                            HStack {
                                Text(q == .original && effectiveNeedsTimelineFix ? "原画（流畅优化）" : q.label)
                                if isQualitySelected(q) {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
                Divider()
                Section("解码") {
                    ForEach(DecodeMode.allCases) { mode in
                        Button {
                            player.setDecodeMode(mode)
                        } label: {
                            HStack {
                                Text(mode.label)
                                if player.decodeMode == mode {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
                Divider()
                Section("预读缓冲") {
                    ForEach(BufferPreset.allCases) { preset in
                        Button {
                            player.setBufferPreset(preset)
                        } label: {
                            HStack {
                                Text(preset.label)
                                if player.bufferPreset == preset {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.caption.weight(.semibold))
                    Text("\(selectedQuality.shortBadge) · \(player.decodeMode.shortLabel)")
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(.white.opacity(0.22), lineWidth: 0.8))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("调整画质码率 / 软硬解切换 / 缓冲")

            // Audio tracks menu
            Menu {
                if player.audioTracks.isEmpty {
                    Text("无可选音轨")
                } else {
                    ForEach(player.audioTracks) { track in
                        Button {
                            player.selectAudioTrack(track.id)
                        } label: {
                            HStack {
                                Text(track.displayName)
                                if track.id == player.selectedAudioId {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            } label: {
                hudIconPill("waveform")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("音轨")

            // Subtitle tracks menu
            Menu {
                Button {
                    player.selectSubtitleTrack(0)
                } label: {
                    HStack {
                        Text("关闭字幕")
                        if player.selectedSubId == 0 {
                            Image(systemName: "checkmark")
                        }
                    }
                }
                Divider()
                ForEach(player.subtitleTracks) { track in
                    Button {
                        player.selectSubtitleTrack(track.id)
                    } label: {
                        HStack {
                            Text(track.displayName)
                            if track.id == player.selectedSubId {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
                Divider()
                if allowsOnlineSubtitles {
                    Button {
                        showSubtitleSearchSheet = true
                    } label: {
                        Label("搜索并匹配在线字幕...", systemImage: "magnifyingglass")
                    }
                }
                Button("导入本地外挂字幕 / ZIP...") {
                    pickLocalSubtitle()
                }
                Divider()
                Menu("时间轴偏移（\(String(format: "%+.1fs", player.subDelay))）") {
                    Button("提前 0.5 秒 (Z)") {
                        player.adjustSubDelay(-0.5)
                        showOSD(String(format: "字幕偏移 %+.1fs", player.subDelay))
                    }
                    Button("延后 0.5 秒 (X)") {
                        player.adjustSubDelay(0.5)
                        showOSD(String(format: "字幕偏移 %+.1fs", player.subDelay))
                    }
                    Button("重置偏移 (0s)") {
                        player.setSubDelay(0)
                        showOSD("字幕偏移已重置")
                    }
                }
                Menu("字幕字号（\(player.subFontSize)）") {
                    ForEach([("小", 36), ("标准", 46), ("大", 56), ("特大", 66)], id: \.1) { label, sz in
                        Button {
                            player.setSubFontSize(sz)
                        } label: {
                            HStack {
                                Text(label)
                                if player.subFontSize == sz { Image(systemName: "checkmark") }
                            }
                        }
                    }
                }
            } label: {
                hudIconPill("captions.bubble")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("字幕")

            // Playback speed menu
            Menu {
                ForEach(speeds, id: \.self) { spd in
                    Button {
                        player.setSpeed(spd)
                    } label: {
                        HStack {
                            Text(String(format: "%.2gx", spd))
                            if abs(player.playbackSpeed - spd) < 0.01 {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Text(String(format: "%.2gx", player.playbackSpeed))
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().stroke(.white.opacity(0.18), lineWidth: 0.8))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("播放倍速")

            Button {
                showStats.toggle()
            } label: {
                hudIconPill(showStats ? "info.circle.fill" : "info.circle")
            }
            .buttonStyle(.plain)
            .help("播放统计信息 (I)")

            Button(action: toggleFullscreen) {
                hudIconPill("arrow.up.left.and.arrow.down.right")
            }
            .buttonStyle(.plain)
            .help("全屏 (F)")
        }
        .padding(.horizontal, 26)
        .padding(.top, 22)
        .padding(.bottom, 26)
        .background(
            LinearGradient(
                colors: [.black.opacity(0.75), .clear],
                startPoint: .top,
                endPoint: .bottom
            )
        )
    }

    // MARK: - Bottom Floating Apple TV Control Pill

    private var bottomHUD: some View {
        VStack(spacing: 12) {
            // Jellyfin / Apple TV dual-layer timeline:
            // Layer 1: Track background
            // Layer 2: Transcoded / Buffered range bar (cyan tint for transcode, soft white for direct buffer)
            // Layer 3: Active playback bar + hover timestamp tooltip
            VStack(spacing: 7) {
                GeometryReader { geo in
                    let effectiveTime = isDraggingScrubber ? dragProgress * player.duration : player.currentTime
                    let playRatio = player.duration > 0 ? min(max(effectiveTime / player.duration, 0), 1) : 0
                    let loadedStart = selectedQuality.isTranscoded ? player.bufferedFrom : 0
                    let loadedEnd = selectedQuality.isTranscoded
                        ? max(player.bufferedUntil, player.transcodeUntil)
                        : player.bufferedUntil
                    let startRatio = player.duration > 0 ? min(max(loadedStart / player.duration, 0), 1) : 0
                    let loadedRatio = player.duration > 0 ? min(max(loadedEnd / player.duration, playRatio), 1) : playRatio
                    let barHeight: CGFloat = (isDraggingScrubber || hoverScrubRatio != nil) ? 7 : 5

                    ZStack(alignment: .leading) {
                        // Track background
                        Capsule()
                            .fill(.white.opacity(0.20))
                            .frame(height: barHeight)

                        // Buffered / Transcoded progress bar (accurately anchored to RAM cache window)
                        if loadedRatio > startRatio + 0.001 {
                            Capsule()
                                .fill(selectedQuality.isTranscoded ? Color.cyan.opacity(0.55) : Color.white.opacity(0.45))
                                .frame(width: max(0, geo.size.width * (loadedRatio - startRatio)), height: barHeight)
                                .offset(x: geo.size.width * startRatio)
                        }

                        // Played progress bar
                        Capsule()
                            .fill(.white)
                            .frame(width: max(0, geo.size.width * playRatio), height: barHeight)

                        // Scrubber thumb
                        Circle()
                            .fill(.white)
                            .frame(width: isDraggingScrubber ? 15 : 11, height: isDraggingScrubber ? 15 : 11)
                            .shadow(radius: 4)
                            .offset(x: max(0, min(geo.size.width - 12, geo.size.width * playRatio - 6)))

                        // Hover / Drag thumbnail preview card + timestamp bubble (YouTube / Apple TV style)
                        if let activeRatio = isDraggingScrubber ? dragProgress : hoverScrubRatio, player.duration > 0 {
                            let previewTime = activeRatio * player.duration
                            let cardW: CGFloat = 176
                            let cardH: CGFloat = 99
                            let clampedX = max(cardW / 2, min(geo.size.width - cardW / 2, geo.size.width * activeRatio))

                            let isFetchingNewBucket = (hoverRequestedBucket >= 0 && hoverRequestedBucket != hoverPreviewBucket)
                            VStack(spacing: 4) {
                                ZStack(alignment: .bottom) {
                                    if let img = hoverPreviewImage {
                                        Image(nsImage: img)
                                            .resizable()
                                            .scaledToFill()
                                            .frame(width: cardW, height: cardH)
                                            .clipped()
                                            .opacity(isFetchingNewBucket ? 0.45 : 1.0)
                                            .blur(radius: isFetchingNewBucket ? 1.5 : 0)
                                    } else {
                                        Color(red: 0.1, green: 0.11, blue: 0.15)
                                            .frame(width: cardW, height: cardH)
                                            .overlay {
                                                ProgressView().controlSize(.small).tint(.white.opacity(0.6))
                                            }
                                    }

                                    HStack(spacing: 4) {
                                        if isFetchingNewBucket {
                                            ProgressView().controlSize(.mini).tint(.white)
                                                .scaleEffect(0.75)
                                        }
                                        Text(formatTime(previewTime))
                                            .font(.caption2.monospacedDigit().weight(.semibold))
                                            .foregroundStyle(.white)
                                    }
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(.black.opacity(0.78), in: Capsule())
                                    .padding(.bottom, 6)
                                }
                                .frame(width: cardW, height: cardH)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .stroke(.white.opacity(0.28), lineWidth: 1)
                                )
                                .shadow(color: .black.opacity(0.65), radius: 14, y: 6)
                            }
                            .position(x: clampedX, y: -(cardH / 2 + 12))
                            .allowsHitTesting(false)
                        }
                    }
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let loc):
                            let r = min(max(loc.x / max(1, geo.size.width), 0), 1)
                            hoverScrubRatio = r
                            if player.duration > 0 {
                                requestHoverPreview(at: r * player.duration)
                            }
                        case .ended:
                            hoverScrubRatio = nil
                            hoverPreviewWorkItem?.cancel()
                        }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { val in
                                isDraggingScrubber = true
                                let r = min(max(val.location.x / max(1, geo.size.width), 0), 1)
                                dragProgress = r
                                if player.duration > 0 {
                                    requestHoverPreview(at: r * player.duration)
                                }
                                revealHUD()
                            }
                            .onEnded { val in
                                let finalRatio = min(max(val.location.x / max(1, geo.size.width), 0), 1)
                                isDraggingScrubber = false
                                if player.duration > 0 {
                                    seekPlayback(to: finalRatio * player.duration)
                                }
                                revealHUD()
                            }
                    )
                }
                .frame(height: 20)

                // Clean Apple TV time row (detailed buffer/transcode telemetry lives in right-click Stats for Nerds)
                HStack {
                    let displayCur = isDraggingScrubber ? dragProgress * player.duration : player.currentTime
                    Text("\(formatTime(displayCur)) / \(formatTime(player.duration))")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(.white.opacity(0.88))

                    Spacer()

                    let remaining = max(0, player.duration - displayCur)
                    Text("-\(formatTime(remaining))")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(.white.opacity(0.75))
                }
            }

            // Transport controls row
            HStack(spacing: 20) {
                // Volume
                HStack(spacing: 8) {
                    Button {
                        player.toggleMute()
                    } label: {
                        Image(systemName: player.isMuted || player.volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .frame(width: 20)
                    }
                    .buttonStyle(.plain)

                    Slider(
                        value: Binding(
                            get: { player.isMuted ? 0 : player.volume },
                            set: { player.setVolume($0) }
                        ),
                        in: 0...150
                    )
                    .frame(width: 96)
                    .tint(.white)
                }
                .frame(width: 140, alignment: .leading)

                Spacer()

                HStack(spacing: 22) {
                    Button {
                        seekRelativePlayback(-10)
                        revealHUD()
                    } label: {
                        Image(systemName: "gobackward.10")
                            .font(.title3)
                    }
                    .buttonStyle(.plain)

                    Button {
                        player.togglePlayPause()
                        revealHUD()
                    } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 24, weight: .semibold))
                            .frame(width: 46, height: 46)
                            .background(.white.opacity(0.18), in: Circle())
                    }
                    .buttonStyle(.plain)

                    Button {
                        seekRelativePlayback(10)
                        revealHUD()
                    } label: {
                        Image(systemName: "goforward.10")
                            .font(.title3)
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                HStack {
                    Spacer()
                    if let nextEp = library.nextEpisode(after: item) {
                        Button {
                            onPlayNext(nextEp)
                        } label: {
                            HStack(spacing: 5) {
                                Text("下一集")
                                Image(systemName: "forward.end.fill")
                            }
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(.white.opacity(0.16), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .frame(width: 140)
            }
            .foregroundStyle(.white)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(.white.opacity(0.16), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.5), radius: 24, y: 10)
        .padding(.horizontal, 36)
        .padding(.bottom, 26)
    }

    private var transcodeReasonText: String {
        if !selectedQuality.isTranscoded {
            return "无需转码 · 本地硬件/软件直解"
        }
        if selectedQuality == .timelineFix || effectiveNeedsTimelineFix {
            return detectedTimelineIssue ?? item.timelineIssue ?? "检测到 B 帧缺 ctts 时间戳表，已自动重建时间轴"
        }
        return "手动选择码率档位 (\(selectedQuality.label))"
    }

    private var statsPanel: some View {
        VStack(alignment: .leading, spacing: 7) {
            // Header row with Copy & Close buttons (YouTube/Jellyfin style)
            HStack(spacing: 8) {
                Circle()
                    .fill(selectedQuality.isTranscoded ? Color.cyan : Color.green)
                    .frame(width: 7, height: 7)
                Text("播放统计信息")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                Spacer()
                Button {
                    copyStatsToClipboard()
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.75))
                }
                .buttonStyle(.plain)
                .help("复制诊断信息")

                Button {
                    withAnimation(.easeOut(duration: 0.16)) {
                        showStats = false
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.75))
                }
                .buttonStyle(.plain)
                .help("关闭 (I)")
            }

            Divider().opacity(0.22)

            // Playback mode & transcode status (Jellyfin Playback Info style)
            statRow("播放模式", selectedQuality.isTranscoded ? "本地实时转码 (Transcode)" : "原画直解 (Direct Play)")
            if selectedQuality.isTranscoded {
                statRow("转码原因", transcodeReasonText)
                statRow("转码管线", player.decodeMode == .software ? "libx264 (CPU) + AAC" : "VideoToolbox H.264 + AAC")
                statRow("转码进度", "\(formatTime(max(player.transcodeUntil, player.bufferedUntil))) · \(player.transcodeSpeed.isEmpty ? "预热中" : player.transcodeSpeed)")
                statRow("内存秒跳窗", "\(formatTime(player.bufferedFrom)) – \(formatTime(player.bufferedUntil)) (0写盘)")
            }

            Divider().opacity(0.14)

            // Video & Audio technical telemetry
            statRow("容器 / 来源", "\(player.stats.containerFormat) · \(library.source(for: item)?.kind.streamDescription ?? "本地直读")")
            statRow("分辨率 / 帧率", "\(player.stats.resolution) @ \(player.stats.fps)")
            statRow("视频编码", "\(player.stats.videoCodec) (\(player.stats.pixelFormat))")
            statRow("解码引擎", "\(player.decodeMode.shortLabel) → \(player.stats.hwdecCurrent)")
            statRow("视频码率 / 丢帧", "\(player.stats.videoBitrate) · 丢帧 \(player.stats.droppedFrames)")
            statRow("音频流", "\(player.stats.audioCodec) · \(player.stats.audioChannels) · \(player.stats.audioSampleRate)")

            Divider().opacity(0.14)

            // Network & buffer + live sparkline
            statRow("已缓冲位置", "\(formatTime(player.bufferedUntil)) (+\(String(format: "%.1f", player.stats.cacheSeconds))s)")
            statRow("实时加载速度", formattedSpeed(player.cacheSpeedBytesPerSec) ?? "空闲")

            if player.speedHistoryMBps.count >= 2 {
                throughputSparkline(samples: player.speedHistoryMBps)
                    .frame(height: 26)
                    .padding(.top, 2)
            }
        }
        .font(.system(size: 11, design: .monospaced))
        .foregroundStyle(.white.opacity(0.9))
        .padding(14)
        .frame(width: 348, alignment: .leading)
        .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(.white.opacity(0.16), lineWidth: 0.8))
        .shadow(color: .black.opacity(0.55), radius: 18, y: 8)
    }

    private func throughputSparkline(samples: [Double]) -> some View {
        let peak = max(samples.max() ?? 1.0, 1.0)
        return GeometryReader { geo in
            let step = geo.size.width / CGFloat(max(1, samples.count - 1))
            ZStack(alignment: .bottomLeading) {
                Path { path in
                    for (idx, val) in samples.enumerated() {
                        let x = CGFloat(idx) * step
                        let y = geo.size.height * (1.0 - CGFloat(min(val / peak, 1.0)))
                        if idx == 0 {
                            path.move(to: CGPoint(x: x, y: geo.size.height))
                            path.addLine(to: CGPoint(x: x, y: y))
                        } else {
                            path.addLine(to: CGPoint(x: x, y: y))
                        }
                    }
                    path.addLine(to: CGPoint(x: CGFloat(samples.count - 1) * step, y: geo.size.height))
                    path.closeSubpath()
                }
                .fill(
                    LinearGradient(
                        colors: [
                            (selectedQuality.isTranscoded ? Color.cyan : Color.green).opacity(0.32),
                            .clear
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )

                Path { path in
                    for (idx, val) in samples.enumerated() {
                        let x = CGFloat(idx) * step
                        let y = geo.size.height * (1.0 - CGFloat(min(val / peak, 1.0)))
                        if idx == 0 {
                            path.move(to: CGPoint(x: x, y: y))
                        } else {
                            path.addLine(to: CGPoint(x: x, y: y))
                        }
                    }
                }
                .stroke(selectedQuality.isTranscoded ? Color.cyan : Color.green, lineWidth: 1.4)
            }
        }
    }

    private func copyStatsToClipboard() {
        let lines = [
            "Lumina Playback Diagnostics",
            "Title: \(item.title)",
            "Mode: \(selectedQuality.isTranscoded ? "Transcode (\(selectedQuality.label))" : "Direct Play")",
            "Reason: \(transcodeReasonText)",
            "Container: \(player.stats.containerFormat)",
            "Video: \(player.stats.resolution) @ \(player.stats.fps), \(player.stats.videoCodec) (\(player.stats.pixelFormat)), \(player.stats.videoBitrate)",
            "Decoder: \(player.decodeMode.shortLabel) -> \(player.stats.hwdecCurrent), Dropped: \(player.stats.droppedFrames)",
            "Audio: \(player.stats.audioCodec), \(player.stats.audioChannels), \(player.stats.audioSampleRate)",
            "Buffer: +\(String(format: "%.1f", player.stats.cacheSeconds))s (until \(formatTime(player.bufferedUntil))), Speed: \(formattedSpeed(player.cacheSpeedBytesPerSec) ?? "0 KB/s")",
            selectedQuality.isTranscoded ? "Transcode: until \(formatTime(player.transcodeUntil)) (\(player.transcodeSpeed))" : nil
        ].compactMap { $0 }.joined(separator: "\n")

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines, forType: .string)
        showOSD("已复制播放诊断信息")
    }

    private func statRow(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).foregroundStyle(.white.opacity(0.55))
            Spacer()
            Text(v).lineLimit(1)
        }
    }

    private func hudIconPill(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .font(.callout.weight(.medium))
            .foregroundStyle(.white)
            .frame(width: 34, height: 34)
            .background(.ultraThinMaterial, in: Circle())
            .overlay(Circle().stroke(.white.opacity(0.18), lineWidth: 0.8))
    }

    // MARK: - Playback Lifecycle & Quality Switching

    private func startPlayback() {
        let startPos = startFromZero ? 0 : (item.isInProgress ? item.playbackPosition : 0)
        let currentItem = item
        detectedNeedsTimelineFix = currentItem.needsTimelineFix
        detectedTimelineIssue = currentItem.timelineIssue
        selectedQuality = currentItem.needsTimelineFix ? .timelineFix : .original

        Task {
            // Fast silent pre-play timeline check if MP4/MOV hasn't been probed yet
            if !currentItem.needsTimelineFix,
               currentItem.probeStatus != .done,
               MP4TimelineInspector.isCandidateExtension(currentItem.fileName),
               let inputStr = library.mediaInputString(for: currentItem, quality: .original) {
                let remoteInfo: (RemoteSourceAccess, String, Int64)? = library.source(for: currentItem)
                    .flatMap { library.remoteAccess(for: $0) }
                    .map { ($0, currentItem.relativePath, currentItem.fileSize) }
                let check = await Task.detached(priority: .userInitiated) {
                    MediaProbeService.quickCheckTimelineFix(
                        input: inputStr,
                        fileName: currentItem.fileName,
                        remoteAccess: remoteInfo
                    )
                }.value
                if check.needsFix {
                    detectedNeedsTimelineFix = true
                    detectedTimelineIssue = check.issue
                    selectedQuality = .timelineFix
                    library.cacheTimelineFixDetection(itemId: currentItem.id, needsFix: true, issue: check.issue)
                }
            }

            let subs = await library.findExternalSubtitles(for: currentItem)
            cachedExternalSubtitles = subs
            reloadStream(at: startPos, quality: selectedQuality)
            if let origInput = library.mediaInputString(for: currentItem, quality: .original) {
                SeekThumbnailService.shared.prewarmTimeline(
                    itemId: currentItem.id,
                    input: origInput,
                    duration: currentItem.duration,
                    isPrivate: library.isPrivateMode
                )
            }
        }
    }

    func switchQuality(_ quality: PlaybackQuality) {
        let resumePos = player.currentTime
        let effectiveQuality: PlaybackQuality = (quality == .original && effectiveNeedsTimelineFix) ? .timelineFix : quality
        selectedQuality = effectiveQuality
        reloadStream(at: resumePos, quality: effectiveQuality)
        revealHUD()
    }

    private func reloadStream(at startPos: Double, quality: PlaybackQuality) {
        let preferSW = (player.decodeMode == .software)
        guard let input = library.mediaInputString(
            for: item,
            quality: quality,
            startSeconds: startPos,
            preferSoftwareEncoder: preferSW
        ) else {
            player.errorMessage = "无法解析视频源路径"
            return
        }

        let currentItem = item
        player.load(
            itemId: currentItem.id,
            url: input,
            startPosition: startPos,
            isTranscoded: quality.isTranscoded,
            knownDuration: item.duration,
            externalSubtitles: cachedExternalSubtitles,
            onFallbackToCompatibleStream: { resumePos in
                selectedQuality = .q1080
                reloadStream(at: resumePos, quality: .q1080)
            }
        ) { pos, dur in
            Task { @MainActor in
                library.savePlaybackProgress(itemId: currentItem.id, position: pos, duration: dur)
            }
        }
    }

    private func requestHoverPreview(at seconds: Double) {
        let dur = player.duration > 1 ? player.duration : item.duration
        guard dur > 1 else { return }
        let bucket = SeekThumbnailService.quantizedBucket(seconds: seconds, duration: dur)
        hoverRequestedBucket = bucket
        if bucket == hoverPreviewBucket && hoverPreviewImage != nil { return }

        let isPriv = library.isPrivateMode
        // Instant 0ms hit from RAM cache
        if let cached = SeekThumbnailService.shared.cachedJPEG(itemId: item.id, bucketSeconds: bucket, isPrivate: isPriv),
           let img = NSImage(data: cached) {
            hoverPreviewBucket = bucket
            hoverPreviewImage = img
            return
        }

        guard let inputStr = library.mediaInputString(for: item, quality: .original) else { return }
        let itemId = item.id
        let dispatchFetch = {
            lastHoverDispatchAt = Date()
            Task {
                if let data = await SeekThumbnailService.shared.fetchPreviewJPEG(
                    itemId: itemId,
                    input: inputStr,
                    seconds: seconds,
                    duration: dur,
                    isPrivate: isPriv
                ), let img = NSImage(data: data) {
                    await MainActor.run {
                        // Accept frames during scrubbing (don't drop live updates while sweeping),
                        // only ignore if an exact newer bucket already arrived.
                        if hoverPreviewBucket != hoverRequestedBucket || bucket == hoverRequestedBucket {
                            hoverPreviewBucket = bucket
                            hoverPreviewImage = img
                        }
                    }
                }
            }
        }

        // Leading + trailing throttle (220ms): smoothly updates thumbnails WHILE sweeping instead of resetting forever!
        hoverPreviewWorkItem?.cancel()
        if Date().timeIntervalSince(lastHoverDispatchAt) >= 0.22 {
            dispatchFetch()
        } else {
            let work = DispatchWorkItem { dispatchFetch() }
            hoverPreviewWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16, execute: work)
        }
    }

    private func seekPlayback(to targetSeconds: Double) {
        let clamped = max(0, player.duration > 0 ? min(targetSeconds, player.duration) : targetSeconds)
        if selectedQuality.isTranscoded {
            // 1. Inside RAM cache window -> 0ms in-place seek without restarting ffmpeg or writing to disk!
            if player.canSeekInRAMCache(to: clamped) {
                debouncedSeekWorkItem?.cancel()
                pendingDebouncedSeekTarget = nil
                seekBlurPreviewImage = nil
                player.seek(to: clamped)
                return
            }
            // 2. Outside RAM cache window -> show soft-blurred keyframe preview immediately ("blur -> sharp")
            //    and coalesce rapid keyboard taps before restarting ffmpeg cleanly!
            pendingDebouncedSeekTarget = clamped
            player.currentTime = clamped

            let dur = player.duration > 1 ? player.duration : item.duration
            let isPriv = library.isPrivateMode
            let bucket = SeekThumbnailService.quantizedBucket(seconds: clamped, duration: dur)
            if let cached = SeekThumbnailService.shared.cachedJPEG(itemId: item.id, bucketSeconds: bucket, isPrivate: isPriv),
               let img = NSImage(data: cached) {
                seekBlurPreviewImage = img
            } else if let inputStr = library.mediaInputString(for: item, quality: .original) {
                let itemId = item.id
                Task {
                    if let data = await SeekThumbnailService.shared.fetchPreviewJPEG(
                        itemId: itemId,
                        input: inputStr,
                        seconds: clamped,
                        duration: dur,
                        isPrivate: isPriv
                    ), let img = NSImage(data: data), pendingDebouncedSeekTarget != nil || player.isBuffering {
                        await MainActor.run { seekBlurPreviewImage = img }
                    }
                }
            }

            debouncedSeekWorkItem?.cancel()
            let work = DispatchWorkItem { [self] in
                if let target = pendingDebouncedSeekTarget {
                    pendingDebouncedSeekTarget = nil
                    reloadStream(at: target, quality: selectedQuality)
                }
            }
            debouncedSeekWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.26, execute: work)
        } else {
            player.seek(to: clamped)
        }
    }

    private func seekRelativePlayback(_ delta: Double) {
        if selectedQuality.isTranscoded {
            let base = pendingDebouncedSeekTarget ?? player.currentTime
            seekPlayback(to: base + delta)
        } else {
            player.seekRelative(delta)
        }
    }

    private func upNextCard(nextEp: MediaItem, countdown: Int) -> some View {
        HStack(spacing: 14) {
            LocalThumbnailImage(path: nextEp.thumbnailPath)
                .frame(width: 112, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 4) {
                Text("即将播放下一集 · \(countdown)s")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.72))
                Text(nextEp.title)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                HStack(spacing: 8) {
                    Button("立即播放") {
                        cancelUpNext()
                        onPlayNext(nextEp)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button("取消") {
                        upNextDismissed = true
                        cancelUpNext()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.top, 2)
            }
        }
        .padding(14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(.white.opacity(0.2), lineWidth: 1))
        .shadow(color: .black.opacity(0.55), radius: 20, y: 8)
    }

    private func startUpNextCountdown() {
        cancelUpNext()
        upNextCountdown = 5
        upNextTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
            Task { @MainActor in
                guard let current = upNextCountdown else { return }
                if current <= 1 {
                    cancelUpNext()
                    if let nextEp = library.nextEpisode(after: item) {
                        onPlayNext(nextEp)
                    }
                } else {
                    upNextCountdown = current - 1
                }
            }
        }
    }

    private func cancelUpNext() {
        upNextTimer?.invalidate()
        upNextTimer = nil
        upNextCountdown = nil
    }

    private func showOSD(_ text: String) {
        withAnimation(.easeOut(duration: 0.14)) {
            osdText = text
        }
        osdWorkItem?.cancel()
        let work = DispatchWorkItem { [self] in
            withAnimation(.easeIn(duration: 0.22)) {
                osdText = nil
            }
        }
        osdWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1, execute: work)
    }

    private func closePlayer() {
        SeekThumbnailService.shared.stopPrewarm(itemId: item.id, isPrivate: library.isPrivateMode)
        if player.currentTime > 2 && player.duration > 5 {
            library.savePlaybackProgress(itemId: item.id, position: player.currentTime, duration: player.duration)
        }
        player.shutdown()
        onClose()
    }

    private var allowsOnlineSubtitles: Bool {
        if library.isPrivateMode { return false }
        return library.source(for: item)?.contentType.allowsOnlineMetadata ?? true
    }

    private func pickLocalSubtitle() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "导入字幕"
        if panel.runModal() == .OK, let url = panel.url {
            if let raw = try? Data(contentsOf: url),
               let saved = try? SubtitleService.installSubtitleBytes(
                   raw,
                   suggestedFileName: url.lastPathComponent,
                   language: "本地导入",
                   provider: "本地导入",
                   for: item,
                   database: library.activeDatabase
               ) {
                player.addSubtitleFile(url: URL(fileURLWithPath: saved.localPath))
                showOSD("已加载字幕 (UTF-8)")
            } else {
                player.addSubtitleFile(url: url)
            }
        }
    }

    private func toggleFullscreen() {
        NSApp.keyWindow?.toggleFullScreen(nil)
    }

    private func revealHUD() {
        NSCursor.setHiddenUntilMouseMoves(false)
        if !showHUD {
            withAnimation(.easeOut(duration: 0.18)) {
                showHUD = true
            }
        }
        hideHUDWorkItem?.cancel()
        let work = DispatchWorkItem { [self] in
            if player.isPlaying && !isDraggingScrubber {
                withAnimation(.easeIn(duration: 0.3)) {
                    showHUD = false
                }
                NSCursor.setHiddenUntilMouseMoves(true)
            }
        }
        hideHUDWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.8, execute: work)
    }

    private func installMonitors() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            switch event.keyCode {
            case 49: // Space
                let willPause = player.isPlaying
                player.togglePlayPause()
                showOSD(willPause ? "已暂停" : "继续播放")
                if willPause { revealHUD() }
                return nil
            case 123: // Left arrow
                let delta: Double = event.modifierFlags.contains(.shift) ? -30 : -5
                seekRelativePlayback(delta)
                showOSD("快退 \(abs(Int(delta))) 秒")
                return nil
            case 124: // Right arrow
                let delta: Double = event.modifierFlags.contains(.shift) ? 30 : 5
                seekRelativePlayback(delta)
                showOSD("快进 \(Int(delta)) 秒")
                return nil
            case 126: // Up arrow
                let nextVol = min(150, player.volume + 10)
                player.setVolume(nextVol)
                showOSD("音量 \(Int(nextVol))%")
                return nil
            case 125: // Down arrow
                let nextVol = max(0, player.volume - 10)
                player.setVolume(nextVol)
                showOSD("音量 \(Int(nextVol))%")
                return nil
            case 53: // Escape
                if let win = NSApp.keyWindow, win.styleMask.contains(.fullScreen) {
                    win.toggleFullScreen(nil)
                } else {
                    closePlayer()
                }
                return nil
            default:
                if let ch = event.charactersIgnoringModifiers?.lowercased() {
                    if ch == "f" {
                        toggleFullscreen()
                        return nil
                    } else if ch == "m" {
                        let willMute = !player.isMuted
                        player.toggleMute()
                        showOSD(willMute ? "已静音" : "取消静音")
                        return nil
                    } else if ch == "i" {
                        showStats.toggle()
                        return nil
                    } else if ch == "z" {
                        player.adjustSubDelay(-0.5)
                        showOSD(String(format: "字幕偏移 %+.1fs", player.subDelay))
                        return nil
                    } else if ch == "x" {
                        player.adjustSubDelay(0.5)
                        showOSD(String(format: "字幕偏移 %+.1fs", player.subDelay))
                        return nil
                    }
                }
                return event
            }
        }

        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { event in
            revealHUD()
            return event
        }
    }

    private func removeMonitors() {
        hideHUDWorkItem?.cancel()
        osdWorkItem?.cancel()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        keyMonitor = nil
        mouseMonitor = nil
    }

    private var bufferingHeadline: String {
        if selectedQuality.isTranscoded {
            return "正在本地转码加载 (\(selectedQuality.shortBadge))..."
        }
        if player.bufferingPercent > 0 && player.bufferingPercent < 100 {
            return "正在缓冲 \(player.bufferingPercent)%"
        }
        return "正在缓冲..."
    }

    private var bufferingSubline: String? {
        var parts: [String] = []
        if let speed = formattedSpeed(player.cacheSpeedBytesPerSec) {
            parts.append("加载速度 \(speed)")
        }
        if selectedQuality.isTranscoded && !player.transcodeSpeed.isEmpty {
            parts.append("转码倍速 \(player.transcodeSpeed)")
        }
        if player.bufferAheadSeconds >= 1 {
            parts.append("已缓冲 \(Int(player.bufferAheadSeconds))s")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func formattedSpeed(_ bytesPerSec: Double) -> String? {
        guard bytesPerSec >= 1024 else { return nil }
        if bytesPerSec >= 1024 * 1024 {
            return String(format: "%.1f MB/s", bytesPerSec / (1024 * 1024))
        }
        return String(format: "%.0f KB/s", bytesPerSec / 1024)
    }

    private func formatTime(_ seconds: Double) -> String {
        let total = Int(max(0, seconds))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}
