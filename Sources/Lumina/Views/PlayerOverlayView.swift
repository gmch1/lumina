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
    @State private var playbackTicket = UUID()
    @State private var handedOffAt: Double?
    private var playingLocally: Bool { handedOffAt == nil && player.isPlaying }
    @State private var selectedQuality: PlaybackQuality = .original
    @State private var detectedNeedsTimelineFix: Bool = false
    @State private var detectedTimelineIssue: String?
    @State private var didFallbackToTranscode: Bool = false
    @State private var cachedExternalSubtitles: [URL] = []
    @State private var cachedNextEpisode: MediaItem? = nil
    @State private var cachedOriginalInput: String? = nil
    @State private var lastMouseRevealAt: CFAbsoluteTime = 0

    private var effectiveNeedsTimelineFix: Bool {
        item.needsTimelineFix || detectedNeedsTimelineFix
    }

    private func isQualitySelected(_ q: PlaybackQuality) -> Bool {
        if q == .original && selectedQuality == .timelineFix { return true }
        return selectedQuality == q
    }

    @State private var showCast = false
    @State private var showHUD = true
    @State private var showStats = false
    @State private var showRemainingTime = false
    @State private var showSubtitleSearchSheet = false
    @State private var isDraggingScrubber = false
    @State private var dragProgress: Double = 0
    @State private var hoverScrubRatio: Double? = nil
    @State private var hoverPreviewImage: NSImage? = nil
    @State private var hoverPreviewBucket: Int = -1
    @State private var hoverRequestedBucket: Int = -1
    @State private var lastHoverDispatchAt: Date = .distantPast
    @State private var hoverPreviewWorkItem: DispatchWorkItem?
    @State private var seekCommittedPointerX: CGFloat? = nil
    @State private var seekBlurPreviewImage: NSImage? = nil
    @State private var hideHUDWorkItem: DispatchWorkItem?
    @State private var osdText: String?
    @State private var osdWorkItem: DispatchWorkItem?
    @State private var debouncedSeekWorkItem: DispatchWorkItem?
    @State private var pendingDebouncedSeekTarget: Double?
    @State private var upNextCountdown: Int?
    @State private var upNextTimer: Timer?
    @State private var upNextDismissed = false
    @State private var isHoveringTopHUD = false
    @State private var isHoveringBottomHUD = false
    @State private var pendingSingleTapWork: DispatchWorkItem?
    @State private var keyMonitor: Any?
    @State private var mouseMonitor: Any?

    private func adjustSubtitle(_ delta: Double) {
        let target = max(-30, min(30, player.subDelay + delta))
        player.setSubDelay(target)
        showOSD(String(format: "字幕偏移 %+.1f 秒", target))
    }

    private func selectSubtitle(_ id: Int) {
        if !library.isPrivateMode {
            UserDefaults.standard.set(id == 0, forKey: "lumina.player.subtitlesOff")
        }
        player.selectSubtitleTrack(id)
    }

    private func rememberLanguage(_ track: PlayerTrack, key: String) {
        guard !library.isPrivateMode, let raw = track.lang?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.lowercased() != "und",
              raw.range(of: "^[a-zA-Z]{2,3}(-[a-zA-Z]{2,4})?$", options: .regularExpression) != nil else { return }
        UserDefaults.standard.set(raw, forKey: "lumina.player.\(key)Language")
        player.updatePreferredLanguage(raw, key: key)
    }

    private let speeds: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // Hardware/Software decoded libmpv video canvas with YouTube/Jellyfin right-click menu
            MPVVideoView(controller: player)
                .ignoresSafeArea()
                .onTapGesture(count: 2) {
                    pendingSingleTapWork?.cancel()
                    pendingSingleTapWork = nil
                    toggleFullscreen()
                }
                .onTapGesture(count: 1) {
                    pendingSingleTapWork?.cancel()
                    let delay = min(0.28, max(0.20, NSEvent.doubleClickInterval * 0.55))
                    let work = DispatchWorkItem { [self] in
                        pendingSingleTapWork = nil
                        let willPause = playingLocally
                        if toggleLocalPlayback() { showOSD(willPause ? "已暂停" : "继续播放") }
                        revealHUD()
                    }
                    pendingSingleTapWork = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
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
                        PlayerStatsHUD.copyDiagnostics(
                            item: item,
                            player: player,
                            selectedQuality: selectedQuality,
                            transcodeReason: transcodeReasonText
                        )
                        showOSD("已复制播放诊断信息")
                    } label: {
                        Label("复制播放诊断信息", systemImage: "doc.on.doc")
                    }

                    Divider()

                    Button {
                        toggleLocalPlayback()
                    } label: {
                        Label(playingLocally ? "暂停" : "播放", systemImage: playingLocally ? "pause" : "play")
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
                                    rememberLanguage(track, key: "audio")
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
                        Button("关闭字幕") { selectSubtitle(0) }
                        if !player.subtitleTracks.isEmpty { Divider() }
                        ForEach(player.subtitleTracks) { track in
                            Button {
                                rememberLanguage(track, key: "subtitle")
                                selectSubtitle(track.id)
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

            // Buffering / loading indicator isolated in its own telemetry-observing view
            if player.isBuffering && player.errorMessage == nil && seekBlurPreviewImage == nil {
                PlayerBufferingOverlayView(
                    telemetry: player.telemetry,
                    selectedQuality: selectedQuality
                )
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

            // Clean, compact error overlay (only appears after all 3 silent auto-fallbacks fail)
            if let err = player.errorMessage {
                let displayMessage = item.isIncompleteDownload
                    ? "该视频尚未下载完成，请等待下载完毕后刷新重试"
                    : err
                VStack(spacing: 12) {
                    Image(systemName: item.isIncompleteDownload ? "arrow.down.circle" : "exclamationmark.circle")
                        .font(.system(size: 26, weight: .medium))
                        .foregroundStyle(item.isIncompleteDownload ? Color.orange : .white.opacity(0.85))
                    Text(item.isIncompleteDownload ? "文件尚未下载完成" : "无法播放该视频")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.white)
                    Text(displayMessage)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 280)
                    HStack(spacing: 10) {
                        Button {
                            selectedQuality = .original
                            didFallbackToTranscode = false
                            player.setDecodeMode(.auto)
                            reloadStream(at: player.currentTime, quality: .original)
                        } label: {
                            Text("重试")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 16)
                                .frame(height: 30)
                                .background(.white, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .pointingHandCursor()

                        Button(action: closePlayer) {
                            Text("返回")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.white.opacity(0.9))
                                .padding(.horizontal, 16)
                                .frame(height: 30)
                                .background(.white.opacity(0.14), in: Capsule())
                                .overlay(Capsule().stroke(.white.opacity(0.18), lineWidth: 0.7))
                        }
                        .buttonStyle(.plain)
                        .pointingHandCursor()
                    }
                    .padding(.top, 2)
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 20)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(.white.opacity(0.16), lineWidth: 0.8))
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
                        .onHover { hovering in
                            isHoveringTopHUD = hovering
                            if hovering {
                                hideHUDWorkItem?.cancel()
                            } else {
                                revealHUD()
                            }
                        }
                    Spacer()
                    bottomHUD
                        .onHover { hovering in
                            isHoveringBottomHUD = hovering
                            if hovering {
                                hideHUDWorkItem?.cancel()
                            } else {
                                revealHUD()
                            }
                        }
                }
                .transition(.opacity.animation(.easeInOut(duration: 0.2)))
            }
        }
        .sheet(isPresented: $showCast) {
            let castTicket = playbackTicket
            DLNACastView(item: item, position: player.currentTime) {
                guard playbackTicket == castTicket, !library.isPrivateMode else { return }
                cancelUpNext()
                pendingSingleTapWork?.cancel()
                handedOffAt = player.activeItemId == item.id ? player.currentTime : 0
                player.holdForCast(true)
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
            player.updateHUDVisibility(hudVisible: showHUD, statsVisible: showStats)
            startPlayback()
            installMonitors()
            revealHUD()
        }
        .onChange(of: showHUD) { _, visible in
            if !visible {
                isHoveringTopHUD = false
                isHoveringBottomHUD = false
            }
            player.updateHUDVisibility(hudVisible: visible, statsVisible: showStats)
        }
        .onChange(of: showSubtitleSearchSheet || showCast) { _, isOpen in
            if isOpen {
                hideHUDWorkItem?.cancel()
                NSCursor.setHiddenUntilMouseMoves(false)
                isHoveringTopHUD = false
                isHoveringBottomHUD = false
            } else {
                revealHUD()
            }
        }
        .onChange(of: showStats) { _, visible in
            player.updateHUDVisibility(hudVisible: showHUD, statsVisible: visible)
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in
            if player.isPlaying {
                player.setPaused(true)
            }
        }
        .onChange(of: item) { previous, current in
            guard previous.id != current.id else { return }
            let oldId = previous.id
            if player.activeItemId == oldId && player.currentTime > 2 && player.duration > 5 {
                library.savePlaybackProgress(for: previous, ticket: playbackTicket, position: player.currentTime, duration: player.duration, refreshShelves: true)
            }
            SeekThumbnailService.shared.stopPrewarm(itemId: oldId, isPrivate: library.isPrivateMode)
            debouncedSeekWorkItem?.cancel()
            debouncedSeekWorkItem = nil
            pendingDebouncedSeekTarget = nil
            hoverPreviewWorkItem?.cancel()
            hoverPreviewWorkItem = nil
            hoverScrubRatio = nil
            seekCommittedPointerX = nil
            hoverPreviewImage = nil
            hoverPreviewBucket = -1
            hoverRequestedBucket = -1
            seekBlurPreviewImage = nil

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
            if reached, handedOffAt == nil, !upNextDismissed, library.nextEpisode(after: item) != nil {
                startUpNextCountdown()
            } else if !reached {
                cancelUpNext()
            }
        }
        .onDisappear {
            cancelUpNext()
            pendingSingleTapWork?.cancel()
            pendingSingleTapWork = nil
            debouncedSeekWorkItem?.cancel()
            hoverPreviewWorkItem?.cancel()
            NSCursor.setHiddenUntilMouseMoves(false)
            removeMonitors()
            player.shutdown()
            playbackTicket = UUID()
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
                .frame(height: LuminaUI.Control.playerButton)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(.white.opacity(0.18), lineWidth: 0.8))
            }
            .buttonStyle(.plain)
            .pointingHandCursor()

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
                    Button {
                        withAnimation(.easeOut(duration: 0.16)) {
                            showStats.toggle()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(selectedQuality.isTranscoded ? Color.orange : Color.green)
                                .frame(width: 6, height: 6)
                            Text(selectedQuality.isTranscoded ? (player.decodeMode == .software ? "软件转码" : "硬件转码") : "原画直解")
                                .font(.caption2.weight(.semibold))
                        }
                        .foregroundStyle(.white.opacity(0.92))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(
                            (selectedQuality.isTranscoded ? Color.orange : Color.green).opacity(0.22),
                            in: Capsule()
                        )
                        .overlay(
                            Capsule().stroke(
                                (selectedQuality.isTranscoded ? Color.orange : Color.green).opacity(0.42),
                                lineWidth: 0.7
                            )
                        )
                    }
                    .buttonStyle(.plain)
                    .pointingHandCursor()
                    .help("\(transcodeReasonText)（点击查看详细播放统计）")
                }
                .font(.caption)
                .foregroundStyle(.white.opacity(0.78))
            }

            Spacer()

            if !library.isPrivateMode && !item.isIncompleteDownload {
                Button { showCast = true } label: {
                    hudIconPill("airplayvideo")
                }
                .buttonStyle(.plain)
                .pointingHandCursor()
                .help("投屏到电视或投影仪")
            }

            // Quality / Bitrate & Hardware/Software Decode Menu
            Menu {
                Section("画质") {
                    ForEach(PlaybackQuality.userSelectableCases) { q in
                        Button {
                            resetHUDHoverAndReveal()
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
                            resetHUDHoverAndReveal()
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
                            resetHUDHoverAndReveal()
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
                .frame(height: LuminaUI.Control.playerButton)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(.white.opacity(0.22), lineWidth: 0.8))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .pointingHandCursor()
            .fixedSize()
            .help("调整画质码率 / 软硬解切换 / 缓冲")

            // Audio tracks menu
            Menu {
                if player.audioTracks.isEmpty {
                    Text("无可选音轨")
                } else {
                    ForEach(player.audioTracks) { track in
                        Button {
                            resetHUDHoverAndReveal()
                            rememberLanguage(track, key: "audio")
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
            .menuIndicator(.hidden)
            .pointingHandCursor()
            .fixedSize()
            .help("音轨")

            // Subtitle tracks menu
            Menu {
                Button {
                    resetHUDHoverAndReveal()
                    selectSubtitle(0)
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
                        resetHUDHoverAndReveal()
                        rememberLanguage(track, key: "subtitle")
                        selectSubtitle(track.id)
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
                    resetHUDHoverAndReveal()
                    pickLocalSubtitle()
                }
                Divider()
                Menu("时间轴偏移（\(String(format: "%+.1fs", player.subDelay))）") {
                    Button("提前 0.5 秒 (Z)") {
                        resetHUDHoverAndReveal()
                        adjustSubtitle(-0.5)
                    }
                    Button("延后 0.5 秒 (X)") {
                        resetHUDHoverAndReveal()
                        adjustSubtitle(0.5)
                    }
                    Button("重置偏移 (0s)") {
                        resetHUDHoverAndReveal()
                        player.setSubDelay(0)
                        showOSD("字幕偏移已重置")
                    }
                }
                Menu("字幕字号（\(player.subFontSize)）") {
                    ForEach([("小", 36), ("标准", 46), ("大", 56), ("特大", 66)], id: \.1) { label, sz in
                        Button {
                            resetHUDHoverAndReveal()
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
            .menuIndicator(.hidden)
            .pointingHandCursor()
            .fixedSize()
            .help("字幕")

            // Playback speed menu
            Menu {
                ForEach(speeds, id: \.self) { spd in
                    Button {
                        resetHUDHoverAndReveal()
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
                    .frame(height: LuminaUI.Control.playerButton)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().stroke(.white.opacity(0.18), lineWidth: 0.8))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .pointingHandCursor()
            .fixedSize()
            .help("播放倍速")

            Button {
                showStats.toggle()
            } label: {
                hudIconPill(showStats ? "info.circle.fill" : "info.circle")
            }
            .buttonStyle(.plain)
            .pointingHandCursor()
            .help("播放统计信息 (I)")

            Button(action: toggleFullscreen) {
                hudIconPill("arrow.up.left.and.arrow.down.right")
            }
            .buttonStyle(.plain)
            .pointingHandCursor()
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
            // Isolated timeline scrubber observing `player.telemetry` directly (zero whole-view redraws!)
            PlayerTimelineScrubberView(
                telemetry: player.telemetry,
                duration: player.duration,
                isBuffering: player.isBuffering,
                hasError: player.errorMessage != nil,
                hasSeekBlur: seekBlurPreviewImage != nil,
                selectedQuality: selectedQuality,
                isDraggingScrubber: $isDraggingScrubber,
                dragProgress: $dragProgress,
                hoverScrubRatio: $hoverScrubRatio,
                hoverPreviewImage: hoverPreviewImage,
                hoverPreviewBucket: hoverPreviewBucket,
                hoverRequestedBucket: hoverRequestedBucket,
                seekCommittedPointerX: $seekCommittedPointerX,
                showRemainingTime: $showRemainingTime,
                onRequestPreview: { requestHoverPreview(at: $0) },
                onCancelPreview: { hoverPreviewWorkItem?.cancel() },
                onSeekCommit: { seekPlayback(to: $0, immediate: true) },
                onRevealHUD: { revealHUD() }
            )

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
                    .pointingHandCursor()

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

                HStack(spacing: 24) {
                    Button {
                        seekRelativePlayback(-10)
                        revealHUD()
                    } label: {
                        Image(systemName: "gobackward.10")
                            .font(.system(size: 22, weight: .medium))
                            .frame(width: LuminaUI.Control.transport, height: LuminaUI.Control.transport)
                            .background(.white.opacity(0.10), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .pointingHandCursor()

                    Button {
                        toggleLocalPlayback()
                        revealHUD()
                    } label: {
                        Image(systemName: playingLocally ? "pause.fill" : "play.fill")
                            .font(.system(size: 24, weight: .semibold))
                            .frame(width: LuminaUI.Control.transport, height: LuminaUI.Control.transport)
                            .foregroundStyle(LuminaUI.canvas)
                            .background(.white, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .pointingHandCursor()

                    Button {
                        seekRelativePlayback(10)
                        revealHUD()
                    } label: {
                        Image(systemName: "goforward.10")
                            .font(.system(size: 22, weight: .medium))
                            .frame(width: LuminaUI.Control.transport, height: LuminaUI.Control.transport)
                            .background(.white.opacity(0.10), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .pointingHandCursor()
                }

                Spacer()

                HStack {
                    Spacer()
                    if let nextEp = cachedNextEpisode {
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
                        .pointingHandCursor()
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
        if didFallbackToTranscode {
            return "原画解码失败，已自动降级为兼容硬件转码流"
        }
        if selectedQuality == .timelineFix || effectiveNeedsTimelineFix {
            return detectedTimelineIssue ?? item.timelineIssue ?? "检测到 B 帧缺 ctts 时间戳表，已自动重建时间轴"
        }
        return "手动选择码率档位 (\(selectedQuality.label))"
    }

    private var statsPanel: some View {
        PlayerStatsHUD(
            item: item,
            sourceStreamDescription: library.source(for: item)?.kind.streamDescription ?? "本地直读",
            player: player,
            telemetry: player.telemetry,
            selectedQuality: selectedQuality,
            transcodeReason: transcodeReasonText,
            onCopyFeedback: { showOSD("已复制播放诊断信息") },
            onClose: {
                withAnimation(.easeOut(duration: 0.16)) {
                    showStats = false
                }
            }
        )
    }

    private func hudIconPill(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .font(.callout.weight(.medium))
            .foregroundStyle(.white)
            .frame(width: LuminaUI.Control.playerButton, height: LuminaUI.Control.playerButton)
            .background(.ultraThinMaterial, in: Circle())
            .overlay(Circle().stroke(.white.opacity(0.18), lineWidth: 0.8))
    }

    // MARK: - Playback Lifecycle & Quality Switching

    @discardableResult
    private func toggleLocalPlayback() -> Bool {
        // A stop, close or late heartbeat is not a request to take over the TV.
        if let position = handedOffAt {
            guard !library.isPrivateMode, library.item(id: item.id)?.fileFingerprint == item.fileFingerprint else {
                showOSD("影片已变更，请重新打开")
                return false
            }
            if player.activeItemId != item.id {
                startPlayback(returningFromCast: true)
                return true
            }
            let session = library.beginPlayback(item, returningFromCast: true)
            handedOffAt = nil
            playbackTicket = session.ticket
            player.reclaimAfterCast(progressWriter(for: item, ticket: session.ticket))
            // Keep a local seek. Never fall back to a database position from before the cast.
            if session.resume > 0, abs(player.currentTime - position) < 2, abs(session.resume - position) >= 2 {
                if selectedQuality.isTranscoded && !player.canSeekInRAMCache(to: session.resume) {
                    reloadStream(at: session.resume, quality: selectedQuality)
                    return true
                }
                player.seek(to: session.resume)
            }
            // A delayed pause notification cannot tell us which way to toggle.
            player.setPaused(false)
        } else {
            player.togglePlayPause()
        }
        return true
    }

    private func startPlayback(returningFromCast: Bool = false) {
        handedOffAt = nil
        player.holdForCast(false)
        let session = library.beginPlayback(item, returningFromCast: returningFromCast)
        playbackTicket = session.ticket
        let startPos = startFromZero && !returningFromCast ? 0 : session.resume
        let currentItem = item
        let startTicket = playbackTicket
        didFallbackToTranscode = false
        detectedNeedsTimelineFix = currentItem.needsTimelineFix
        detectedTimelineIssue = currentItem.timelineIssue
        selectedQuality = currentItem.needsTimelineFix ? .timelineFix : .original
        cachedNextEpisode = library.nextEpisode(after: currentItem)
        let origInput = library.mediaInputString(for: currentItem, quality: .original)
        cachedOriginalInput = origInput

        Task {
            // Fast silent pre-play timeline check if MP4/MOV hasn't been probed yet
            if !currentItem.needsTimelineFix,
               currentItem.probeStatus != .done,
               MP4TimelineInspector.isCandidateExtension(currentItem.fileName),
               let inputStr = origInput {
                let remoteInfo: (RemoteSourceAccess, String, Int64)? = library.source(for: currentItem)
                    .flatMap { library.remoteAccess(for: $0) }
                    .map { ($0, currentItem.relativePath, currentItem.fileSize) }
                let isPriv = library.isPrivateMode
                let check = await Task.detached(priority: .userInitiated) {
                    MediaProbeService.quickCheckTimelineFix(
                        input: inputStr,
                        fileName: currentItem.fileName,
                        remoteAccess: remoteInfo,
                        isPrivate: isPriv
                    )
                }.value
                guard startTicket == playbackTicket else { return }
                if check.needsFix {
                    detectedNeedsTimelineFix = true
                    detectedTimelineIssue = check.issue
                    selectedQuality = .timelineFix
                    library.cacheTimelineFixDetection(for: currentItem, needsFix: true, issue: check.issue)
                }
            }

            let subs = await library.findExternalSubtitles(for: currentItem)
            guard startTicket == playbackTicket else { return }
            cachedExternalSubtitles = subs
            reloadStream(at: startPos, quality: selectedQuality)
            if let origInput {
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
        didFallbackToTranscode = false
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
            player.isBuffering = false
            seekBlurPreviewImage = nil
            player.errorMessage = "找不到该视频的来源路径，请确认媒体库或磁盘已连接"
            return
        }

        let currentItem = item
        let ticket = playbackTicket
        player.load(
            itemId: currentItem.id,
            url: input,
            startPosition: startPos,
            isTranscoded: quality.isTranscoded,
            knownDuration: item.duration,
            externalSubtitles: cachedExternalSubtitles,
            onFallbackToCompatibleStream: { resumePos in
                didFallbackToTranscode = true
                selectedQuality = .q1080
                reloadStream(at: resumePos, quality: .q1080)
            },
            onSaveProgress: progressWriter(for: currentItem, ticket: ticket)
        )
    }

    private func progressWriter(for currentItem: MediaItem, ticket: UUID) -> (Double, Double, Bool) -> Void {
        { [library] pos, dur, isTerminating in
            if isTerminating && Thread.isMainThread {
                MainActor.assumeIsolated {
                    library.savePlaybackProgress(
                        for: currentItem, ticket: ticket,
                        position: pos,
                        duration: dur,
                        refreshShelves: false,
                        synchronousDB: true
                    )
                }
            } else {
                Task { @MainActor in
                    library.savePlaybackProgress(
                        for: currentItem, ticket: ticket,
                        position: pos,
                        duration: dur,
                        refreshShelves: false,
                        synchronousDB: false
                    )
                }
            }
        }
    }

    private func requestHoverPreview(at seconds: Double) {
        let dur = player.duration > 1 ? player.duration : item.duration
        guard dur > 1 else { return }
        let bucket = SeekThumbnailService.quantizedBucket(seconds: seconds, duration: dur)
        hoverRequestedBucket = bucket
        if bucket == hoverPreviewBucket && hoverPreviewImage != nil {
            hoverPreviewWorkItem?.cancel()
            return
        }

        let isPriv = library.isPrivateMode
        let itemId = item.id
        // Instant 0ms hit from pre-decoded image cache (zero main-thread JPEG decoding!)
        if let decodedHit = SeekThumbnailService.shared.cachedDecodedImage(itemId: itemId, bucketSeconds: bucket, isPrivate: isPriv) {
            hoverPreviewWorkItem?.cancel()
            hoverPreviewBucket = bucket
            hoverPreviewImage = decodedHit
            return
        }
        if let cached = SeekThumbnailService.shared.cachedJPEG(itemId: itemId, bucketSeconds: bucket, isPrivate: isPriv) {
            hoverPreviewWorkItem?.cancel()
            Task.detached(priority: .userInitiated) {
                if let img = SeekThumbnailService.shared.decodeAndCacheImage(from: cached, itemId: itemId, bucketSeconds: bucket, isPrivate: isPriv) {
                    await MainActor.run {
                        guard self.item.id == itemId, (!isPriv || library.isPrivateMode), hoverRequestedBucket == bucket else { return }
                        hoverPreviewBucket = bucket
                        hoverPreviewImage = img
                    }
                }
            }
            return
        }
        if let nearest = SeekThumbnailService.shared.nearestCachedJPEG(itemId: itemId, seconds: seconds, maxDeltaSeconds: 90, isPrivate: isPriv) {
            let currentDist = hoverPreviewBucket >= 0 ? abs(hoverPreviewBucket - bucket) : Int.max
            let nearestDist = abs(nearest.bucket - bucket)
            if hoverPreviewImage == nil || nearestDist < currentDist {
                if let decodedNearest = SeekThumbnailService.shared.cachedDecodedImage(itemId: itemId, bucketSeconds: nearest.bucket, isPrivate: isPriv) {
                    hoverPreviewBucket = nearest.bucket
                    hoverPreviewImage = decodedNearest
                } else {
                    Task.detached(priority: .userInitiated) {
                        if let img = SeekThumbnailService.shared.decodeAndCacheImage(from: nearest.data, itemId: itemId, bucketSeconds: nearest.bucket, isPrivate: isPriv) {
                            await MainActor.run {
                                guard self.item.id == itemId, (!isPriv || library.isPrivateMode), hoverPreviewBucket != hoverRequestedBucket else { return }
                                let liveCurDist = hoverPreviewBucket >= 0 ? abs(hoverPreviewBucket - hoverRequestedBucket) : Int.max
                                let liveNewDist = abs(nearest.bucket - hoverRequestedBucket)
                                if hoverPreviewImage == nil || liveNewDist < liveCurDist {
                                    hoverPreviewBucket = nearest.bucket
                                    hoverPreviewImage = img
                                }
                            }
                        }
                    }
                }
            }
        }

        guard let inputStr = cachedOriginalInput ?? library.mediaInputString(for: item, quality: .original) else { return }
        let dispatchFetch = {
            lastHoverDispatchAt = Date()
            Task {
                if let data = await SeekThumbnailService.shared.fetchPreviewJPEG(
                    itemId: itemId,
                    input: inputStr,
                    seconds: seconds,
                    duration: dur,
                    isPrivate: isPriv
                ) {
                    let img = await Task.detached(priority: .userInitiated) {
                        SeekThumbnailService.shared.decodeAndCacheImage(from: data, itemId: itemId, bucketSeconds: bucket, isPrivate: isPriv)
                    }.value
                    if let img {
                        await MainActor.run {
                            guard self.item.id == itemId, (!isPriv || library.isPrivateMode) else { return }
                            if hoverPreviewBucket != hoverRequestedBucket || bucket == hoverRequestedBucket {
                                hoverPreviewBucket = bucket
                                hoverPreviewImage = img
                            }
                        }
                    }
                }
            }
        }

        // Fast leading + trailing throttle (90ms) backed by in-process CLibAV (~30–60ms per frame)
        hoverPreviewWorkItem?.cancel()
        if Date().timeIntervalSince(lastHoverDispatchAt) >= 0.09 {
            dispatchFetch()
        } else {
            let work = DispatchWorkItem { dispatchFetch() }
            hoverPreviewWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.07, execute: work)
        }
    }

    private func seekPlayback(to targetSeconds: Double, immediate: Bool = false) {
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
            // 2. Outside RAM cache window -> show soft-blurred keyframe preview immediately ("blur -> sharp").
            //    Click / drag-release fires immediately (0ms); rapid keyboard taps debounce (260ms).
            player.telemetry.currentTime = clamped

            let dur = player.duration > 1 ? player.duration : item.duration
            let isPriv = library.isPrivateMode
            let itemId = item.id
            let bucket = SeekThumbnailService.quantizedBucket(seconds: clamped, duration: dur)
            let fallbackCached: (data: Data, bucket: Int)? =
                SeekThumbnailService.shared.cachedJPEG(itemId: itemId, bucketSeconds: bucket, isPrivate: isPriv).map { ($0, bucket) }
                ?? SeekThumbnailService.shared.nearestCachedJPEG(itemId: itemId, seconds: clamped, maxDeltaSeconds: 90, isPrivate: isPriv)

            if let img = SeekThumbnailService.shared.cachedDecodedImage(itemId: itemId, bucketSeconds: bucket, isPrivate: isPriv) {
                seekBlurPreviewImage = img
            } else if let fb = fallbackCached {
                Task.detached(priority: .userInitiated) {
                    // Store under `fb.bucket` (NOT `bucket`) so nearest-frame fallback never poisons exact hover buckets!
                    if let img = SeekThumbnailService.shared.decodeAndCacheImage(from: fb.data, itemId: itemId, bucketSeconds: fb.bucket, isPrivate: isPriv) {
                        await MainActor.run {
                            if self.item.id == itemId && (!isPriv || library.isPrivateMode) && (player.isBuffering || pendingDebouncedSeekTarget != nil) {
                                seekBlurPreviewImage = img
                            }
                        }
                    }
                }
            } else if let inputStr = cachedOriginalInput ?? library.mediaInputString(for: item, quality: .original) {
                let itemId = item.id
                Task {
                    if let data = await SeekThumbnailService.shared.fetchPreviewJPEG(
                        itemId: itemId,
                        input: inputStr,
                        seconds: clamped,
                        duration: dur,
                        isPrivate: isPriv
                    ), let img = NSImage(data: data) {
                        await MainActor.run {
                            guard self.item.id == itemId, (pendingDebouncedSeekTarget != nil || player.isBuffering) else { return }
                            seekBlurPreviewImage = img
                        }
                    }
                }
            }

            debouncedSeekWorkItem?.cancel()
            if immediate {
                pendingDebouncedSeekTarget = nil
                // Flip isBuffering synchronously on MainActor before reloadStream so blur backdrop never flashes off!
                player.isBuffering = true
                reloadStream(at: clamped, quality: selectedQuality)
            } else {
                pendingDebouncedSeekTarget = clamped
                let work = DispatchWorkItem { [self] in
                    if let target = pendingDebouncedSeekTarget {
                        pendingDebouncedSeekTarget = nil
                        player.isBuffering = true
                        reloadStream(at: target, quality: selectedQuality)
                    }
                }
                debouncedSeekWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.26, execute: work)
            }
        } else {
            player.seek(to: clamped)
        }
    }

    private func seekRelativePlayback(_ delta: Double) {
        if selectedQuality.isTranscoded {
            let base = pendingDebouncedSeekTarget ?? player.currentTime
            seekPlayback(to: base + delta, immediate: false)
        } else {
            player.seekRelative(delta)
        }
    }

    private func upNextCard(nextEp: MediaItem, countdown: Int) -> some View {
        PlayerUpNextCard(
            nextEpisode: nextEp,
            countdown: countdown,
            onPlayNow: {
                cancelUpNext()
                onPlayNext(nextEp)
            },
            onCancel: {
                upNextDismissed = true
                cancelUpNext()
            }
        )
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
        if player.activeItemId == item.id && player.currentTime > 2 && player.duration > 5 {
            library.savePlaybackProgress(
                for: item, ticket: playbackTicket,
                position: player.currentTime,
                duration: player.duration,
                refreshShelves: true,
                synchronousDB: true
            )
        }
        player.shutdown(skipProgressFlush: true)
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
                let savedURL = URL(fileURLWithPath: saved.localPath)
                if !cachedExternalSubtitles.contains(savedURL) {
                    cachedExternalSubtitles.append(savedURL)
                }
                player.addSubtitleFile(url: savedURL)
                showOSD("已加载字幕")
            } else {
                if !cachedExternalSubtitles.contains(url) {
                    cachedExternalSubtitles.append(url)
                }
                player.addSubtitleFile(url: url)
            }
        }
    }

    private func toggleFullscreen() {
        isHoveringTopHUD = false
        isHoveringBottomHUD = false
        NSApp.keyWindow?.toggleFullScreen(nil)
    }

    private func resetHUDHoverAndReveal() {
        // Native macOS NSMenu popups can swallow SwiftUI `.onHover(false)` when clicking an item outside the bar
        isHoveringTopHUD = false
        isHoveringBottomHUD = false
        revealHUD()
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
            if player.isPlaying
                && !isDraggingScrubber
                && !isHoveringTopHUD
                && !isHoveringBottomHUD
                && hoverScrubRatio == nil
                && !showSubtitleSearchSheet && !showCast {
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
            // Never hijack keystrokes while typing in a text field, when system modifiers (⌘/⌃/⌥) are held,
            // or while a modal sheet (e.g. Subtitle Search) is open.
            if showSubtitleSearchSheet || showCast { return event }
            if !event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
                return event
            }
            if let keyWin = NSApp.keyWindow {
                if !keyWin.sheets.isEmpty { return event }
                if keyWin.firstResponder is NSTextView { return event }
            }
            switch event.keyCode {
            case 49: // Space
                let willPause = playingLocally
                if toggleLocalPlayback() { showOSD(willPause ? "已暂停" : "继续播放") }
                // Always re-arm auto-hide timer if HUD is visible so Space-resume never leaves HUD stuck!
                if willPause || showHUD { revealHUD() }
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
                        adjustSubtitle(-0.5)
                        return nil
                    } else if ch == "x" {
                        adjustSubtitle(0.5)
                        return nil
                    }
                }
                return event
            }
        }

        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { event in
            if showSubtitleSearchSheet || showCast { return event }
            let now = CFAbsoluteTimeGetCurrent()
            if !showHUD || (now - lastMouseRevealAt) >= 0.25 {
                lastMouseRevealAt = now
                revealHUD()
            }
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
}

/// Isolated buffering indicator observing high-frequency `PlaybackTelemetryModel` directly.
private struct PlayerBufferingOverlayView: View {
    @ObservedObject var telemetry: PlaybackTelemetryModel
    let selectedQuality: PlaybackQuality

    private var headline: String {
        if selectedQuality.isTranscoded {
            return "正在加载 (\(selectedQuality.shortBadge))..."
        }
        if telemetry.bufferingPercent > 0 && telemetry.bufferingPercent < 100 {
            return "正在缓冲 \(telemetry.bufferingPercent)%"
        }
        return "正在缓冲..."
    }

    private var subline: String? {
        var parts: [String] = []
        if let speed = PlayerStatsHUD.formatSpeed(telemetry.cacheSpeedBytesPerSec) {
            parts.append("加载速度 \(speed)")
        }
        if selectedQuality.isTranscoded && !telemetry.transcodeSpeed.isEmpty {
            parts.append("转码倍速 \(telemetry.transcodeSpeed)")
        }
        if telemetry.bufferAheadSeconds >= 1 {
            parts.append("已缓冲 \(Int(telemetry.bufferAheadSeconds))s")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(spacing: 10) {
            ProgressView()
                .controlSize(.large)
                .tint(.white)
            Text(headline)
                .font(.callout.weight(.medium))
                .foregroundStyle(.white.opacity(0.95))
            if let sub = subline {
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
}

/// Isolated timeline scrubber observing `PlaybackTelemetryModel` so 4Hz progress ticks
/// never trigger whole-PlayerOverlayView SwiftUI body redraws.
private struct PlayerTimelineScrubberView: View {
    @ObservedObject var telemetry: PlaybackTelemetryModel
    let duration: Double
    let isBuffering: Bool
    let hasError: Bool
    let hasSeekBlur: Bool
    let selectedQuality: PlaybackQuality
    @Binding var isDraggingScrubber: Bool
    @Binding var dragProgress: Double
    @Binding var hoverScrubRatio: Double?
    let hoverPreviewImage: NSImage?
    let hoverPreviewBucket: Int
    let hoverRequestedBucket: Int
    @Binding var seekCommittedPointerX: CGFloat?
    @Binding var showRemainingTime: Bool
    let onRequestPreview: (Double) -> Void
    let onCancelPreview: () -> Void
    let onSeekCommit: (Double) -> Void
    let onRevealHUD: () -> Void

    var body: some View {
        VStack(spacing: 7) {
            GeometryReader { geo in
                let effectiveTime = isDraggingScrubber ? dragProgress * duration : telemetry.currentTime
                let playRatio = duration > 0 ? min(max(effectiveTime / duration, 0), 1) : 0
                let loadedStart = selectedQuality.isTranscoded ? telemetry.bufferedFrom : 0
                let loadedEnd = selectedQuality.isTranscoded
                    ? max(telemetry.bufferedUntil, telemetry.transcodeUntil)
                    : telemetry.bufferedUntil
                let startRatio = duration > 0 ? min(max(loadedStart / duration, 0), 1) : 0
                let loadedRatio = duration > 0 ? min(max(loadedEnd / duration, playRatio), 1) : playRatio
                let barHeight: CGFloat = (isDraggingScrubber || hoverScrubRatio != nil) ? 7 : 5

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(.white.opacity(0.20))
                        .frame(height: barHeight)

                    if loadedRatio > startRatio + 0.001 {
                        Capsule()
                            .fill(selectedQuality.isTranscoded ? Color.cyan.opacity(0.55) : Color.white.opacity(0.45))
                            .frame(width: max(0, geo.size.width * (loadedRatio - startRatio)), height: barHeight)
                            .offset(x: geo.size.width * startRatio)
                    }

                    Capsule()
                        .fill(LuminaUI.mint)
                        .frame(width: max(0, geo.size.width * playRatio), height: barHeight)

                    Circle()
                        .fill(.white)
                        .frame(width: isDraggingScrubber ? 15 : 11, height: isDraggingScrubber ? 15 : 11)
                        .shadow(radius: 4)
                        .offset(x: max(0, min(geo.size.width - 12, geo.size.width * playRatio - 6)))

                    let isCenterBufferingVisible = (isBuffering && !hasError && !hasSeekBlur)
                    if let activeRatio = isDraggingScrubber ? dragProgress : hoverScrubRatio, duration > 0 {
                        let previewTime = activeRatio * duration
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
                                            if !isCenterBufferingVisible {
                                                ProgressView().controlSize(.small).tint(.white.opacity(0.6))
                                            }
                                        }
                                }

                                HStack(spacing: 4) {
                                    if hoverPreviewImage != nil && isFetchingNewBucket && !isCenterBufferingVisible {
                                        ProgressView().controlSize(.mini).tint(.white)
                                            .scaleEffect(0.75)
                                    }
                                    Text(TimeFormatHelper.format(previewTime))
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
                        .position(x: clampedX, y: -(cardH / 2 + 22))
                        .allowsHitTesting(false)
                    }
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .pointingHandCursor()
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let loc):
                        if let committedX = seekCommittedPointerX {
                            guard abs(loc.x - committedX) >= 4 else { return }
                            seekCommittedPointerX = nil
                        }
                        let r = min(max(loc.x / max(1, geo.size.width), 0), 1)
                        hoverScrubRatio = r
                        if duration > 0 {
                            onRequestPreview(r * duration)
                        }
                    case .ended:
                        hoverScrubRatio = nil
                        seekCommittedPointerX = nil
                        onCancelPreview()
                    }
                }
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { val in
                            if abs(val.translation.width) >= 3 || isDraggingScrubber {
                                isDraggingScrubber = true
                                seekCommittedPointerX = nil
                                let r = min(max(val.location.x / max(1, geo.size.width), 0), 1)
                                dragProgress = r
                                if duration > 0 {
                                    onRequestPreview(r * duration)
                                }
                            }
                            onRevealHUD()
                        }
                        .onEnded { val in
                            let finalRatio = min(max(val.location.x / max(1, geo.size.width), 0), 1)
                            isDraggingScrubber = false
                            hoverScrubRatio = nil
                            onCancelPreview()
                            seekCommittedPointerX = val.location.x
                            if duration > 0 {
                                onSeekCommit(finalRatio * duration)
                            }
                            onRevealHUD()
                        }
                )
            }
            .frame(height: 20)

            HStack {
                let displayCur = isDraggingScrubber ? dragProgress * duration : telemetry.currentTime
                Text(TimeFormatHelper.format(displayCur))
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(.white.opacity(0.9))

                Spacer()

                let remaining = max(0, duration - displayCur)
                Button {
                    showRemainingTime.toggle()
                } label: {
                    Text(showRemainingTime ? "剩余 \(TimeFormatHelper.format(remaining))" : TimeFormatHelper.format(duration))
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(.white.opacity(0.75))
                }
                .buttonStyle(.plain)
                .pointingHandCursor()
                .help("点击切换总时长 / 剩余时长")
            }
        }
    }
}
