import SwiftUI

enum SidebarDestination: Hashable {
    case home
    case movies
    case shows
    case homeMedia
    case folders
    case allVideos
    case source(UUID)
}

struct MainContentView: View {
    @EnvironmentObject private var library: LibraryManager
    @ObservedObject private var remoteServer = RemoteWebServer.shared
    @ObservedObject private var taskCenter = BackgroundTaskCenter.shared

    @State private var selection: SidebarDestination? = .home
    @State private var searchText = ""
    @FocusState private var isSearchFocused: Bool
    @State private var showAddSourceSheet = false
    @State private var editingSource: MediaSource?
    @State private var showSettingsSheet = false
    @State private var settingsInitialTab: SettingsSheet.SettingsTab? = nil
    @State private var showPinSheet = false
    @State private var showWebQRPopover = false
    @State private var showConsolePopover = false
    @State private var confirmQuickClearProgress = false
    @State private var inspectedItem: MediaItem?
    @State private var selectedSeries: SeriesGroup?
    @State private var activePlaybackItem: MediaItem?
    @State private var activePlaybackStartFromZero = false
    @State private var activePhotoLightbox: (photos: [MediaItem], index: Int)? = nil

    private var backgroundCanvas: Color {
        library.isPrivateMode
            ? Color(red: 0.052, green: 0.045, blue: 0.088)
            : Color(red: 0.047, green: 0.052, blue: 0.068)
    }

    var body: some View {
        ZStack {
            NavigationSplitView {
                sidebarView
                    .navigationSplitViewColumnWidth(min: 215, ideal: 235, max: 280)
            } detail: {
                ZStack {
                    // Deep Apple TV ambient dark background
                    backgroundCanvas.ignoresSafeArea()
                    RadialGradient(
                        colors: [
                            library.isPrivateMode ? Color.indigo.opacity(0.16) : Color.white.opacity(0.05),
                            .clear
                        ],
                        center: .top,
                        startRadius: 20,
                        endRadius: 640
                    )
                    .ignoresSafeArea()

                    if let series = selectedSeries,
                       let liveSeries = library.seriesGroups.first(where: { $0.id == series.id }) {
                        SeriesDetailView(
                            series: liveSeries,
                            onBack: { selectedSeries = nil },
                            onPlay: { item, fromStart in startPlayback(item, fromStart: fromStart) },
                            onInspect: { inspectedItem = $0 }
                        )
                    } else {
                        detailContent
                    }
                }
                .safeAreaInset(edge: .top, spacing: 0) {
                    topBarView
                }
            }
            .sheet(isPresented: $showAddSourceSheet) {
                AddSourceSheet()
                    .environmentObject(library)
            }
            .sheet(item: $editingSource) { src in
                AddSourceSheet(editingSource: src)
                    .environmentObject(library)
            }
            .sheet(isPresented: $showSettingsSheet) {
                SettingsSheet(initialTab: settingsInitialTab)
                    .environmentObject(library)
            }
            .sheet(isPresented: $showPinSheet) {
                PrivatePinSheet(
                    mode: PrivateSpaceManager.shared.isConfigured ? .unlock : .setup,
                    onSuccess: {
                        selectedSeries = nil
                        inspectedItem = nil
                        searchText = ""
                        selection = .home
                        library.enterPrivateMode()
                    },
                    onResetSpace: {
                        library.resetPrivateSpaceCompletely()
                    }
                )
            }
            .sheet(item: $inspectedItem) { item in
                MediaDetailView(
                    item: refreshedItem(item),
                    source: library.source(for: item),
                    onPlay: { fromStart in
                        inspectedItem = nil
                        startPlayback(item, fromStart: fromStart)
                    },
                    onToggleWatched: {
                        library.toggleWatched(item: item)
                    },
                    onResetProgress: {
                        library.resetPlaybackProgress(item: item)
                    },
                    onDelete: {
                        let target = refreshedItem(item)
                        let wasPrivate = library.isPrivateMode
                        let gen: UInt64? = wasPrivate ? PrivateSpaceManager.shared.currentSessionGeneration() : nil
                        inspectedItem = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                            guard library.isPrivateMode == wasPrivate else { return }
                            if let gen, !PrivateSpaceManager.shared.isSessionValid(generation: gen) { return }
                            library.requestDeleteMedia(items: [target])
                        }
                    }
                )
            }
            .sheet(item: $library.pendingDeleteRequest) { req in
                DeleteMediaSheet(request: req)
                    .environmentObject(library)
            }

            // Full-bleed Photo Lightbox for Home Photos
            if let lightbox = activePhotoLightbox {
                PhotoLightboxView(
                    photos: lightbox.photos,
                    currentIndex: lightbox.index,
                    onClose: { activePhotoLightbox = nil },
                    onDeletePhoto: { deletedPhoto in
                        library.requestDeleteMedia(
                            items: [deletedPhoto],
                            title: "删除照片「\(deletedPhoto.title)」"
                        ) { deletedIds in
                            let delSet = Set(deletedIds)
                            if let cur = activePhotoLightbox {
                                let remaining = cur.photos.filter { !delSet.contains($0.id) }
                                if remaining.isEmpty {
                                    activePhotoLightbox = nil
                                } else {
                                    activePhotoLightbox = (remaining, min(cur.index, remaining.count - 1))
                                }
                            }
                        }
                    }
                )
                .environmentObject(library)
                .transition(.opacity.animation(.easeInOut(duration: 0.2)))
                .zIndex(95)
            }

            // Full-bleed Apple TV Theater Player overlay
            if let playItem = activePlaybackItem {
                PlayerOverlayView(
                    item: playItem,
                    startFromZero: activePlaybackStartFromZero,
                    onClose: {
                        activePlaybackItem = nil
                    },
                    onPlayNext: { next in
                        activePlaybackStartFromZero = false
                        activePlaybackItem = next
                    }
                )
                .environmentObject(library)
                .transition(.opacity.animation(.easeInOut(duration: 0.22)))
                .zIndex(100)
            }
        }
        .onChange(of: selection) { _, _ in
            selectedSeries = nil
        }
        .onChange(of: library.items.map(\.id)) { _, liveIds in
            let idSet = Set(liveIds)
            if let cur = selectedSeries, !library.seriesGroups.contains(where: { $0.id == cur.id }) {
                selectedSeries = nil
            }
            if let insp = inspectedItem, !idSet.contains(insp.id) {
                inspectedItem = nil
            }
            if let play = activePlaybackItem, !idSet.contains(play.id) {
                activePlaybackItem = nil
            }
            if let lb = activePhotoLightbox {
                let remaining = lb.photos.filter { idSet.contains($0.id) }
                if remaining.isEmpty {
                    activePhotoLightbox = nil
                } else if remaining.count != lb.photos.count {
                    activePhotoLightbox = (remaining, min(lb.index, remaining.count - 1))
                }
            }
        }
        .onChange(of: library.isPrivateMode) { wasPrivate, nowPrivate in
            if wasPrivate && !nowPrivate {
                // Instant zero-trace exit from Private Space
                activePlaybackItem = nil
                activePhotoLightbox = nil
                selectedSeries = nil
                inspectedItem = nil
                showConsolePopover = false
                showWebQRPopover = false
                showAddSourceSheet = false
                editingSource = nil
                confirmQuickClearProgress = false
                searchText = ""
                selection = .home
            }
        }
    }

    // MARK: - Sidebar

    private var sidebarView: some View {
        List(selection: $selection) {
            // Minimalist brand header
            HStack(spacing: 10) {
                LuminaBrandMark(size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Lumina")
                        .font(LuminaUI.Font.brandTitle)
                        .foregroundStyle(.white.opacity(0.96))
                    if library.isPrivateMode {
                        Text("隐私空间")
                            .font(LuminaUI.Font.micro)
                            .foregroundStyle(Color.indigo.opacity(0.95))
                    }
                }
            }
            .padding(.vertical, 6)
            .listRowSeparator(.hidden)

            Section("浏览") {
                sidebarRow("首页", icon: "play.tv")
                    .tag(SidebarDestination.home)
                sidebarRow("电影", icon: "film")
                    .tag(SidebarDestination.movies)
                sidebarRow("剧集", icon: "tv")
                    .tag(SidebarDestination.shows)
                sidebarRow("家庭视频与照片", icon: "photo.on.rectangle.angled")
                    .tag(SidebarDestination.homeMedia)
                sidebarRow("文件夹", icon: "folder")
                    .tag(SidebarDestination.folders)
                sidebarRow("全部视频", icon: "square.grid.2x2")
                    .tag(SidebarDestination.allVideos)
            }

            Section {
                ForEach(library.sources) { src in
                    HStack(spacing: 9) {
                        Image(systemName: src.kind.iconName)
                            .font(.system(size: LuminaUI.Icon.sm, weight: .medium))
                            .foregroundStyle(sourceAccentColor(src.kind))
                            .frame(width: 20)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(src.name)
                                .lineLimit(1)
                            Text("\(src.contentType.label) · \(src.kind.shortBadge)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .tag(SidebarDestination.source(src.id))
                    .contextMenu {
                        Button("刷新", systemImage: "arrow.clockwise") {
                            Task { await library.scanSource(src) }
                        }
                        Button("一键刮削", systemImage: "sparkles") {
                            library.scrapeSource(src, forceRefresh: false)
                        }
                        Button("强制全部重刮", systemImage: "arrow.triangle.2.circlepath") {
                            library.forceRescrapeSource(src)
                        }
                        Button("编辑...", systemImage: "pencil") {
                            editingSource = src
                        }
                        Divider()
                        Button("移除媒体库", systemImage: "trash", role: .destructive) {
                            if selection == .source(src.id) { selection = .home }
                            library.removeSource(src)
                        }
                    }
                }

                Button {
                    showAddSourceSheet = true
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: "plus.circle")
                            .font(.system(size: LuminaUI.Icon.sm, weight: .medium))
                            .frame(width: 20)
                        Text("添加媒体库...")
                    }
                    .foregroundStyle(.white.opacity(0.82))
                }
                .buttonStyle(.plain)
                .pointingHandCursor()
                .padding(.vertical, 4)
            } header: {
                Text("媒体库")
            }
        }
        .listStyle(.sidebar)
        .luminaOverlayScrollbar()
        .safeAreaInset(edge: .bottom) {
            if let banner = library.statusBanner {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(banner)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.ultraThinMaterial)
            }
        }
    }

    // MARK: - Top Bar

    private var topBarView: some View {
        HStack(spacing: 12) {
            if selectedSeries != nil {
                Button {
                    selectedSeries = nil
                } label: {
                    Label("返回", systemImage: "chevron.left")
                        .font(.callout.weight(.medium))
                }
                .buttonStyle(.plain)
                .pointingHandCursor()
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.ultraThinMaterial, in: Capsule())
            } else {
                Text(currentPageTitle)
                    .font(LuminaUI.Font.pageTitle)
                    .foregroundStyle(.white.opacity(0.95))
            }

            Spacer()

            if let err = library.errorBanner {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(err)
                        .font(.caption)
                        .lineLimit(1)
                    Button {
                        library.errorBanner = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2)
                    }
                    .buttonStyle(.plain)
                    .pointingHandCursor()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.orange.opacity(0.16), in: Capsule())
            }

            // Search pill
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("搜索影片、剧集、文件名... (⌘F)", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.callout)
                    .focused($isSearchFocused)
                    .onExitCommand {
                        if !searchText.isEmpty {
                            searchText = ""
                        } else {
                            isSearchFocused = false
                        }
                    }
                    .frame(minWidth: 150, idealWidth: 205, maxWidth: 220)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .pointingHandCursor()
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().stroke(isSearchFocused ? Color.white.opacity(0.32) : Color.white.opacity(0.12), lineWidth: 0.8))
            .background(
                Button("") {
                    if activePlaybackItem == nil && activePhotoLightbox == nil {
                        isSearchFocused = true
                    }
                }
                .keyboardShortcut("f", modifiers: .command)
                .opacity(0)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            )

            // Subtle LAN Remote Access indicator pill with instant QR code popover (normal space only)
            if remoteServer.isRunning && !library.isPrivateMode {
                Button {
                    remoteServer.refreshAddresses()
                    showWebQRPopover.toggle()
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(Color.green)
                            .frame(width: 6.5, height: 6.5)
                        Text(verbatim: "网页端 :\(remoteServer.activePort)")
                            .font(.caption.monospacedDigit().weight(.medium))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().stroke(Color.green.opacity(0.38), lineWidth: 0.8))
                }
                .buttonStyle(.plain)
                .pointingHandCursor()
                .help("扫码或复制局域网访问地址")
                .popover(isPresented: $showWebQRPopover, arrowEdge: .bottom) {
                    VStack(spacing: 12) {
                        if let primary = remoteServer.lanAddresses.first {
                            let urlStr = primary.urlString(port: remoteServer.activePort)
                            LANQRCodeView(text: urlStr, size: 136)
                            Text("手机 / 平板扫码打开")
                                .font(.callout.weight(.semibold))
                            Text(urlStr)
                                .font(.caption.monospaced().weight(.medium))
                                .foregroundStyle(.cyan)
                                .textSelection(.enabled)
                            HStack(spacing: 8) {
                                Button("复制") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(urlStr, forType: .string)
                                    showWebQRPopover = false
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)

                                Button("打开") {
                                    if let u = URL(string: urlStr) {
                                        NSWorkspace.shared.open(u)
                                    }
                                    showWebQRPopover = false
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)

                                Button("设置") {
                                    showWebQRPopover = false
                                    settingsInitialTab = .remote
                                    showSettingsSheet = true
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        } else {
                            Text("未检测到局域网 IPv4 地址")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(16)
                    .frame(width: 224)
                }
            }

            // Private Space key / lock button
            if library.isPrivateMode {
                Button {
                    confirmQuickClearProgress = true
                } label: {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: LuminaUI.Icon.sm, weight: .medium))
                        .frame(width: LuminaUI.Control.topBarButton, height: LuminaUI.Control.topBarButton)
                        .background(.ultraThinMaterial, in: Circle())
                        .overlay(Circle().stroke(Color.indigo.opacity(0.35), lineWidth: 0.7))
                }
                .buttonStyle(.plain)
                .pointingHandCursor()
                .help("一键清理隐私空间观看进度")
                .confirmationDialog("一键清理隐私空间观看进度？", isPresented: $confirmQuickClearProgress) {
                    Button("立即清理全部观看进度与已看状态", role: .destructive) {
                        library.clearActivePlaybackHistory()
                    }
                    Button("取消", role: .cancel) {}
                }

                Button {
                    lockPrivateSpaceImmediately()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "lock.open.fill")
                            .font(.system(size: LuminaUI.Icon.xs, weight: .semibold))
                        Text("锁定退出")
                            .font(LuminaUI.Font.captionMedium)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .frame(height: LuminaUI.Control.topBarButton)
                    .background(Color.indigo.opacity(0.75), in: Capsule())
                    .overlay(Capsule().stroke(Color.indigo.opacity(0.95), lineWidth: 0.8))
                }
                .buttonStyle(.plain)
                .pointingHandCursor()
                .help("立即锁定并退出隐私空间 (⌘⇧L)")
                .keyboardShortcut("l", modifiers: [.command, .shift])
            } else {
                Button {
                    PrivateSpaceManager.shared.refreshConfiguredState()
                    showPinSheet = true
                } label: {
                    Image(systemName: "key")
                        .font(.system(size: LuminaUI.Icon.sm, weight: .medium))
                        .frame(width: LuminaUI.Control.topBarButton, height: LuminaUI.Control.topBarButton)
                        .background(.ultraThinMaterial, in: Circle())
                        .overlay(Circle().stroke(.white.opacity(0.12), lineWidth: 0.7))
                }
                .buttonStyle(.plain)
                .pointingHandCursor()
                .help("隐私空间")
            }

            // Compact Console & Task Queue pill (shows live progress when running, subtle icon when idle)
            let activeTask = taskCenter.activeTask(isPrivate: library.isPrivateMode)
            Button {
                showConsolePopover.toggle()
            } label: {
                if let activeTask {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(activeTask.totalUnits > 0
                             ? "\(activeTask.kind.shortLabel) \(activeTask.completedUnits)/\(activeTask.totalUnits)"
                             : "\(activeTask.kind.shortLabel)中")
                            .font(.caption.monospacedDigit().weight(.medium))
                    }
                    .padding(.horizontal, 10)
                    .frame(height: LuminaUI.Control.topBarButton)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().stroke(Color.cyan.opacity(0.45), lineWidth: 0.8))
                } else {
                    Image(systemName: "waveform.path.ecg")
                        .font(.system(size: LuminaUI.Icon.sm, weight: .medium))
                        .frame(width: LuminaUI.Control.topBarButton, height: LuminaUI.Control.topBarButton)
                        .background(.ultraThinMaterial, in: Circle())
                        .overlay(Circle().stroke(.white.opacity(0.12), lineWidth: 0.7))
                }
            }
            .buttonStyle(.plain)
            .pointingHandCursor()
            .help("控制台：内存、网络与任务队列")
            .popover(isPresented: $showConsolePopover, arrowEdge: .bottom) {
                ConsolePopoverView()
                    .environmentObject(library)
            }

            Button {
                settingsInitialTab = nil
                showSettingsSheet = true
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: LuminaUI.Icon.sm, weight: .medium))
                    .frame(width: LuminaUI.Control.topBarButton, height: LuminaUI.Control.topBarButton)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(Circle().stroke(.white.opacity(0.12), lineWidth: 0.7))
            }
            .buttonStyle(.plain)
            .pointingHandCursor()
            .help("偏好设置 (⌘,)")
            .keyboardShortcut(",", modifiers: .command)

            Button {
                library.scrapeAll(forceRefresh: false)
            } label: {
                Image(systemName: "sparkles")
                    .font(.system(size: LuminaUI.Icon.sm, weight: .medium))
                    .frame(width: LuminaUI.Control.topBarButton, height: LuminaUI.Control.topBarButton)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(Circle().stroke(.white.opacity(0.12), lineWidth: 0.7))
            }
            .buttonStyle(.plain)
            .pointingHandCursor()
            .help("一键刮削（右键强制重刮）")
            .disabled(library.sources.isEmpty || library.isScanning)
            .contextMenu {
                Button("增量刮削", systemImage: "sparkles") {
                    library.scrapeAll(forceRefresh: false)
                }
                Button("强制全部重刮", systemImage: "arrow.triangle.2.circlepath") {
                    library.scrapeAll(forceRefresh: true)
                }
            }

            Button {
                library.rescanAll()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: LuminaUI.Icon.sm, weight: .medium))
                    .frame(width: LuminaUI.Control.topBarButton, height: LuminaUI.Control.topBarButton)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(Circle().stroke(.white.opacity(0.12), lineWidth: 0.7))
            }
            .buttonStyle(.plain)
            .pointingHandCursor()
            .help("刷新全部媒体库")
            .disabled(library.sources.isEmpty || library.isScanning)

            Button {
                showAddSourceSheet = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "plus")
                        .font(.system(size: LuminaUI.Icon.xs, weight: .semibold))
                    Text("添加媒体库")
                        .font(LuminaUI.Font.callout)
                }
                .padding(.horizontal, 14)
                .frame(height: LuminaUI.Control.topBarButton)
                .background(.white.opacity(0.14), in: Capsule())
                .overlay(Capsule().stroke(.white.opacity(0.16), lineWidth: 0.7))
            }
            .buttonStyle(.plain)
            .pointingHandCursor()
        }
        .padding(.horizontal, 26)
        .padding(.top, 12)
        .padding(.bottom, 10)
        .background(
            LinearGradient(
                colors: [backgroundCanvas.opacity(0.95), backgroundCanvas.opacity(0.0)],
                startPoint: .top,
                endPoint: .bottom
            )
        )
    }

    // MARK: - Detail Views

    @ViewBuilder
    private var detailContent: some View {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty {
            let matched = library.items.filter { item in
                item.title.localizedCaseInsensitiveContains(query)
                    || (item.secondaryTitle?.localizedCaseInsensitiveContains(query) ?? false)
                    || (item.seriesName?.localizedCaseInsensitiveContains(query) ?? false)
                    || item.fileName.localizedCaseInsensitiveContains(query)
            }
            let matchedVideos = matched.filter { $0.mediaKind != .photo }
            let matchedPhotos = matched.filter { $0.mediaKind == .photo }
            searchResultsView(videos: matchedVideos, photos: matchedPhotos)
        } else {
            switch selection ?? .home {
            case .home:
                HomeView(
                    onAddSource: { showAddSourceSheet = true },
                    onOpenHomeMedia: { selection = .homeMedia },
                    onOpenSource: { selection = .source($0.id) },
                    onPlay: { item, fromStart in startPlayback(item, fromStart: fromStart) },
                    onInspect: { inspectedItem = $0 },
                    onOpenSeries: { selectedSeries = $0 }
                )

            case .movies:
                MediaCollectionBrowseView(
                    items: library.movieItems,
                    emptyMessage: "当前分类下还没有电影文件",
                    onPlay: { item, fromStart in startPlayback(item, fromStart: fromStart) },
                    onInspect: { inspectedItem = $0 }
                )
                .id("movies")

            case .shows:
                showsGrid(groups: library.seriesGroups)

            case .homeMedia:
                HomeMediaView(
                    sourceId: nil,
                    onPlayVideo: { startPlayback($0, fromStart: false) },
                    onOpenPhoto: { photo, all in
                        let idx = all.firstIndex(where: { $0.id == photo.id }) ?? 0
                        activePhotoLightbox = (all, idx)
                    }
                )

            case .folders:
                AllFoldersBrowseView(
                    onPlay: { item, fromStart in startPlayback(item, fromStart: fromStart) },
                    onInspect: { inspectedItem = $0 },
                    onOpenPhoto: { photo, all in
                        let idx = all.firstIndex(where: { $0.id == photo.id }) ?? 0
                        activePhotoLightbox = (all, idx)
                    }
                )

            case .allVideos:
                MediaCollectionBrowseView(
                    items: library.recentlyAddedItems,
                    emptyMessage: "当前分类下还没有视频文件",
                    onPlay: { item, fromStart in startPlayback(item, fromStart: fromStart) },
                    onInspect: { inspectedItem = $0 }
                )
                .id("allVideos")

            case .source(let srcId):
                if let src = library.sources.first(where: { $0.id == srcId }) {
                    if src.contentType == .homeMedia {
                        HomeMediaView(
                            sourceId: srcId,
                            onPlayVideo: { startPlayback($0, fromStart: false) },
                            onOpenPhoto: { photo, all in
                                let idx = all.firstIndex(where: { $0.id == photo.id }) ?? 0
                                activePhotoLightbox = (all, idx)
                            }
                        )
                    } else {
                        LibrarySourceView(
                            source: src,
                            onPlay: { item, fromStart in startPlayback(item, fromStart: fromStart) },
                            onInspect: { inspectedItem = $0 },
                            onOpenPhoto: { photo, all in
                                let idx = all.firstIndex(where: { $0.id == photo.id }) ?? 0
                                activePhotoLightbox = (all, idx)
                            }
                        )
                    }
                } else {
                    emptySectionView(message: "未找到该媒体库")
                }
            }
        }
    }

    private func searchResultsView(videos: [MediaItem], photos: [MediaItem]) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if videos.isEmpty && photos.isEmpty {
                    emptySectionView(message: "未找到匹配的影片、剧集或照片")
                } else {
                    if !videos.isEmpty {
                        VStack(alignment: .leading, spacing: 14) {
                            Text("视频 (\(videos.count))")
                                .font(LuminaUI.Font.sectionTitle)
                                .padding(.horizontal, 28)
                            LazyVGrid(
                                columns: LuminaUI.Grid.cardColumns,
                                spacing: LuminaUI.Grid.rowSpacing
                            ) {
                                ForEach(videos) { item in
                                    MediaCardView(
                                        item: item,
                                        onPlay: { startPlayback(item, fromStart: false) },
                                        onInspect: { inspectedItem = item },
                                        onPlayFromStart: { startPlayback(item, fromStart: true) },
                                        onToggleWatched: { library.toggleWatched(item: item) }
                                    )
                                }
                            }
                            .padding(.horizontal, 28)
                        }
                    }

                    if !photos.isEmpty {
                        VStack(alignment: .leading, spacing: 14) {
                            Text("照片 (\(photos.count))")
                                .font(LuminaUI.Font.sectionTitle)
                                .padding(.horizontal, 28)
                            LazyVGrid(
                                columns: LuminaUI.Grid.cardColumns,
                                spacing: LuminaUI.Grid.rowSpacing
                            ) {
                                ForEach(Array(photos.enumerated()), id: \.element.id) { idx, photo in
                                    VStack(alignment: .leading, spacing: 6) {
                                        LocalThumbnailImage(path: photo.thumbnailPath)
                                            .frame(height: LuminaUI.Card.thumbHeight)
                                            .frame(minWidth: 0, maxWidth: .infinity)
                                            .clipped()
                                            .clipShape(RoundedRectangle(cornerRadius: LuminaUI.Radius.md, style: .continuous))
                                            .overlay(RoundedRectangle(cornerRadius: LuminaUI.Radius.md, style: .continuous).stroke(.white.opacity(0.12), lineWidth: 0.8))
                                        Text(photo.title)
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(.white.opacity(0.9))
                                            .lineLimit(1)
                                    }
                                    .contentShape(Rectangle())
                                    .pointingHandCursor()
                                    .contextMenu {
                                        Button("查看原图", systemImage: "photo") {
                                            activePhotoLightbox = (photos, idx)
                                        }
                                        Divider()
                                        Button("删除文件...", systemImage: "trash", role: .destructive) {
                                            library.requestDeleteMedia(items: [photo], title: "删除照片「\(photo.title)」")
                                        }
                                    }
                                    .onTapGesture {
                                        activePhotoLightbox = (photos, idx)
                                    }
                                }
                            }
                            .padding(.horizontal, 28)
                        }
                    }
                }
            }
            .padding(.top, 12)
            .padding(.bottom, 40)
        }
        .luminaOverlayScrollbar()
    }

    private func showsGrid(groups: [SeriesGroup]) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if groups.isEmpty {
                    emptySectionView(message: "暂无剧集")
                } else {
                    LazyVGrid(
                        columns: LuminaUI.Grid.cardColumns,
                        spacing: LuminaUI.Grid.rowSpacing
                    ) {
                        ForEach(groups) { group in
                            SeriesCardView(series: group) {
                                selectedSeries = group
                            }
                        }
                    }
                    .padding(.horizontal, 28)
                }
            }
            .padding(.top, 12)
            .padding(.bottom, 40)
        }
        .luminaOverlayScrollbar()
    }

    private func emptySectionView(message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "film.stack")
                .font(.system(size: LuminaUI.Icon.empty, weight: .light))
                .foregroundStyle(.white.opacity(0.3))
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 120)
    }

    private var currentPageTitle: String {
        switch selection ?? .home {
        case .home: return "立即观看"
        case .movies: return "电影"
        case .shows: return "剧集"
        case .homeMedia: return "家庭视频与照片"
        case .folders: return "文件夹"
        case .allVideos: return "全部视频"
        case .source(let id):
            return library.sources.first(where: { $0.id == id })?.name ?? "媒体库"
        }
    }

    private func sidebarRow(_ title: String, icon: String) -> some View {
        HStack(spacing: 9) {
            Image(systemName: icon)
                .font(.system(size: LuminaUI.Icon.sm, weight: .medium))
                .frame(width: 20)
            Text(title)
        }
    }

    private func sourceAccentColor(_ kind: SourceKind) -> Color {
        switch kind {
        case .local: return .blue
        case .smb: return .cyan
        case .webdav: return .indigo
        case .ftps: return .green
        case .ftp: return .orange
        case .nfs: return .purple
        }
    }

    private func refreshedItem(_ item: MediaItem) -> MediaItem {
        library.items.first(where: { $0.id == item.id }) ?? item
    }

    private func refreshedSeries(_ series: SeriesGroup) -> SeriesGroup {
        library.seriesGroups.first(where: { $0.id == series.id }) ?? series
    }

    private func startPlayback(_ item: MediaItem, fromStart: Bool) {
        activePlaybackStartFromZero = fromStart
        activePlaybackItem = refreshedItem(item)
    }

    private func lockPrivateSpaceImmediately() {
        activePlaybackItem = nil
        activePhotoLightbox = nil
        selectedSeries = nil
        inspectedItem = nil
        showConsolePopover = false
        showWebQRPopover = false
        showAddSourceSheet = false
        editingSource = nil
        confirmQuickClearProgress = false
        searchText = ""
        selection = .home
        library.exitPrivateMode()
    }
}
