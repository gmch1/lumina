import SwiftUI
import AppKit
import ServiceManagement
import CoreImage.CIFilterBuiltins

/// Native CoreImage QR code renderer (zero third-party dependencies) for one-scan phone/iPad LAN access.
struct LANQRCodeView: View {
    let text: String
    var size: CGFloat = 112

    private var qrImage: NSImage? {
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: size, height: size))
    }

    var body: some View {
        Group {
            if let qrImage {
                Image(nsImage: qrImage)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
            } else {
                Image(systemName: "qrcode")
                    .font(.system(size: size * 0.45))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .padding(8)
        .background(.white, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

struct SettingsSheet: View {
    @EnvironmentObject private var library: LibraryManager
    @ObservedObject private var remoteServer = RemoteWebServer.shared
    @ObservedObject private var powerMonitor = PowerStateMonitor.shared
    @ObservedObject private var taskCenter = BackgroundTaskCenter.shared
    @Environment(\.dismiss) private var dismiss

    enum SettingsTab: String, CaseIterable, Identifiable {
        case remote = "网页服务"
        case cast = "投屏"
        case storage = "存储与缓存"
        case subtitles = "字幕服务"
        case security = "安全与关于"

        var id: String { rawValue }
    }

    @State private var selectedTab: SettingsTab = .storage
    @AppStorage("lumina.keepServing") private var keepServing = true
    @AppStorage("lumina.remote.allowFileDeletion") private var allowFileDeletion = false
    @State private var loginStatus = SMAppService.mainApp.status
    @State private var loginError: String?
    @State private var remotePortText = ""
    @State private var stats = StorageStats()
    @State private var openSubtitlesKey = ""
    @State private var assrtToken = ""
    @State private var feedback: (text: String, failed: Bool)?
    @State private var confirmClearThumbnails = false
    @State private var confirmClearHistory = false
    @State private var confirmResetPrivate = false
    @State private var showChangePinSheet = false

    init(initialTab: SettingsTab? = nil) {
        if let initialTab {
            _selectedTab = State(initialValue: initialTab)
        }
    }

    private var visibleTabs: [SettingsTab] {
        library.isPrivateMode
            ? [.storage, .subtitles, .security]
            : [.remote, .cast, .storage, .subtitles, .security]
    }

    private var videoCount: Int {
        library.items.filter { $0.mediaKind != .photo }.count
    }

    private var photoCount: Int {
        library.items.filter { $0.mediaKind == .photo }.count
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Text(library.isPrivateMode ? "隐私空间设置" : "设置")
                    .font(.title2.weight(.semibold))
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .pointingHandCursor()
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 14)

            Picker("设置类别", selection: $selectedTab) {
                ForEach(visibleTabs) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.large)
            .padding(.horizontal, 24)
            .padding(.bottom, 16)
            .onChange(of: selectedTab) { _, _ in
                feedback = nil
            }

            Divider().opacity(0.25)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    switch selectedTab {
                    case .remote:
                        remoteAccessTabView
                    case .cast:
                        DLNASettingsView()
                    case .storage:
                        storageTabView
                    case .subtitles:
                        subtitlesTabView
                    case .security:
                        securityTabView
                    }

                    if let feedback {
                        let tint: Color = feedback.failed ? .orange : .green
                        HStack(spacing: 8) {
                            Image(systemName: feedback.failed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                .foregroundStyle(tint)
                            Text(feedback.text)
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.9))
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
                    }
                }
                .padding(24)
            }
            .luminaOverlayScrollbar()
        }
        .frame(width: 560, height: 500)
        .background(Color(red: 0.085, green: 0.09, blue: 0.11))
        .onAppear {
            if library.isPrivateMode && (selectedTab == .remote || selectedTab == .cast) {
                selectedTab = .storage
            }
            refreshStats()
            remoteServer.refreshAddresses()
            remotePortText = "\(remoteServer.configuredPort)"
            openSubtitlesKey = SubtitleService.openSubtitlesAPIKey
            assrtToken = SubtitleService.assrtToken
        }
        .confirmationDialog("确定清空全部封面缓存？", isPresented: $confirmClearThumbnails) {
            Button("清空并重新生成", role: .destructive) {
                library.clearAndRegenerateThumbnails()
                refreshStats()
                feedback = ("已清空封面缓存，后台重新生成中", false)
            }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog(library.isPrivateMode ? "确定清除隐私空间的观看进度？" : "选择要清理的观看进度范围", isPresented: $confirmClearHistory) {
            if library.isPrivateMode {
                Button("清理隐私观看进度", role: .destructive) {
                    clearHistory("隐私空间")
                }
            } else {
                Button("仅清理普通空间", role: .destructive) {
                    clearHistory("普通空间")
                }
                if PrivateSpaceManager.shared.isConfigured {
                    Button("清理全部空间（含隐私空间）", role: .destructive) {
                        clearHistory("全部空间", includePrivate: true)
                    }
                }
            }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("永久清空隐私空间？", isPresented: $confirmResetPrivate) {
            Button("清空隐私空间全部数据", role: .destructive) {
                library.resetPrivateSpaceCompletely()
                dismiss()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("该操作将永久删除隐私空间内的所有媒体库、加密封面与播放进度，不影响普通媒体库。")
        }
        .sheet(isPresented: $showChangePinSheet) {
            PrivatePinSheet(mode: .changePin) {
                feedback = ("4 位数字密码已修改", false)
            }
        }
    }

    // MARK: - Tab 0: Remote Access (IPv4-Only LAN Jellyfin Web Mode)

    private var remoteAccessTabView: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: remoteServer.isRunning ? "dot.radiowaves.left.and.right" : "globe")
                        .font(.title2)
                        .foregroundStyle(remoteServer.isRunning ? Color.green : .secondary)
                        .frame(width: 30)

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text("网页服务")
                                .font(.headline)
                            if remoteServer.isRunning {
                                Text("运行中")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color.green, in: Capsule())
                                if remoteServer.isPreventingSleep {
                                    Text("防休眠")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.cyan)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(Color.cyan.opacity(0.16), in: Capsule())
                                } else if remoteServer.preventSystemSleep && (!powerMonitor.isOnACPower || powerMonitor.isLowPowerMode) {
                                    Text(powerMonitor.isLowPowerMode ? "低电量" : "电池模式")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.orange)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(Color.orange.opacity(0.16), in: Capsule())
                                }
                            }
                        }
                        Text("同一局域网内的浏览器和 Android 客户端可连接此 Mac。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Toggle("网页服务", isOn: Binding(
                        get: { remoteServer.isEnabledPreference },
                        set: { enabled in
                            remoteServer.setEnabled(enabled)
                            feedback = (enabled ? "网页服务已开启" : "网页服务已关闭", false)
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                }

                Divider().opacity(0.2)

                HStack(spacing: 12) {
                    Text("端口")
                        .font(.callout.weight(.medium))
                    TextField("8096", text: $remotePortText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 84)
                    Button("应用") {
                        let parsed = Int(remotePortText.trimmingCharacters(in: .whitespaces)) ?? 8096
                        let clamped = min(max(parsed, 1024), 65535)
                        remotePortText = "\(clamped)"
                        remoteServer.configuredPort = clamped
                        remoteServer.restartWithConfiguredPort()
                        feedback = ("端口已更新为 \(clamped)", false)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Spacer()

                    Button {
                        remoteServer.refreshAddresses()
                    } label: {
                        Label("刷新", systemImage: "arrow.clockwise")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if let err = remoteServer.lastError {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                }
            }
            .padding(16)
            .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(.white.opacity(0.1), lineWidth: 0.8))

            // Active LAN IPv4 URLs
            if remoteServer.isRunning {
                VStack(alignment: .leading, spacing: 10) {
                    Text("访问地址")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)

                    if remoteServer.lanAddresses.isEmpty {
                        Text("未检测到局域网 IPv4 地址")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
                    } else {
                        if let primary = remoteServer.lanAddresses.first {
                            let primaryURL = primary.urlString(port: remoteServer.activePort)
                            HStack(spacing: 16) {
                                LANQRCodeView(text: primaryURL, size: 112)
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("用手机或平板扫码连接")
                                        .font(.callout.weight(.semibold))
                                    Text(primaryURL)
                                        .font(.caption.monospaced().weight(.semibold))
                                        .foregroundStyle(.cyan)
                                        .textSelection(.enabled)
                                    HStack(spacing: 8) {
                                        Button("复制地址") {
                                            NSPasteboard.general.clearContents()
                                            NSPasteboard.general.setString(primaryURL, forType: .string)
                                            feedback = ("已复制 \(primaryURL)", false)
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)

                                        Button("在浏览器中打开") {
                                            if let u = URL(string: primaryURL) {
                                                NSWorkspace.shared.open(u)
                                            }
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.small)
                                    }
                                    .padding(.top, 2)
                                }
                                Spacer()
                            }
                            .padding(14)
                            .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }

                        if remoteServer.lanAddresses.count > 1 {
                            ForEach(remoteServer.lanAddresses.dropFirst()) { addr in
                                let urlStr = addr.urlString(port: remoteServer.activePort)
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(addr.displayLabel)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        Text(urlStr)
                                            .font(.callout.monospaced().weight(.semibold))
                                            .foregroundStyle(.cyan)
                                            .textSelection(.enabled)
                                    }
                                    Spacer()
                                    Button("复制") {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(urlStr, forType: .string)
                                        feedback = ("已复制 \(urlStr)", false)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                                .padding(10)
                                .background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 12) {
                Label("后台运行", systemImage: "power")
                    .font(.headline)
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("接通电源时保持唤醒")
                            .font(.callout.weight(.medium))
                        Text("连接外接显示器后可合盖使用。Mac 睡眠时服务暂停，唤醒后自动恢复。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("接通电源时保持唤醒", isOn: $remoteServer.preventSystemSleep)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }

                Divider().opacity(0.2)

                Toggle("关闭窗口后在菜单栏保持网页或投屏服务", isOn: $keepServing)
                Toggle("登录 Mac 时启动 Lumina", isOn: Binding(
                    get: { loginStatus == .enabled || loginStatus == .requiresApproval },
                    set: { enabled in
                        do {
                            if enabled { try SMAppService.mainApp.register() }
                            else { try SMAppService.mainApp.unregister() }
                            loginError = nil
                        } catch { loginError = error.localizedDescription }
                        loginStatus = SMAppService.mainApp.status
                    }
                ))
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    loginStatus = SMAppService.mainApp.status
                }
                if loginStatus == .requiresApproval {
                    Button("在系统设置中允许登录项") { SMAppService.openSystemSettingsLoginItems() }
                }
                if let loginError { Text(loginError).foregroundStyle(.orange).font(.caption) }
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .padding(16)
            .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14))

            VStack(alignment: .leading, spacing: 12) {
                Label("访问权限", systemImage: "lock.shield")
                    .font(.headline)
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("允许远程解锁隐私空间")
                            .font(.callout.weight(.medium))
                        Text("需 4 位密码，离开共用设备前请主动锁定")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("允许远程解锁隐私空间", isOn: $remoteServer.allowWebPrivateAccess)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }

                Divider().opacity(0.2)

                Toggle("允许远程删除原文件", isOn: $allowFileDeletion)
                Text("开启后，已连接的设备可以将 Mac 文件移至废纸篓，或永久删除 NAS 文件。移除媒体库会保留原文件。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .padding(16)
            .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14))
        }
    }

    // MARK: - Tab 1: Storage & Cache

    private var storageTabView: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("本地存储占用", systemImage: "internaldrive.fill")
                        .font(.headline)
                    Spacer()
                    Text("总计 \(StorageStats.format(stats.totalBytes))")
                        .font(.callout.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.white.opacity(0.9))
                }

                storageRow(
                    title: "封面缓存",
                    detail: stats.orphanThumbnailCount > 0
                        ? "\(stats.thumbnailCount) 张 · \(stats.orphanThumbnailCount) 张可清理"
                        : "\(stats.thumbnailCount) 张",
                    size: StorageStats.format(stats.thumbnailBytes)
                )
                storageRow(
                    title: "临时字幕",
                    detail: "\(stats.tempSubtitleCount) 个",
                    size: StorageStats.format(stats.tempSubtitleBytes)
                )
                storageRow(
                    title: "已保存字幕",
                    detail: "\(stats.savedSubtitleCount) 个",
                    size: StorageStats.format(stats.savedSubtitleBytes)
                )
                storageRow(
                    title: "索引数据库",
                    detail: photoCount > 0
                        ? "\(library.sources.count) 个库 · \(videoCount) 视频 · \(photoCount) 照片"
                        : "\(library.sources.count) 个库 · \(videoCount) 视频",
                    size: StorageStats.format(stats.databaseBytes)
                )
            }
            .padding(16)
            .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(.white.opacity(0.1), lineWidth: 0.8))

            if !library.isPrivateMode {
                HStack(spacing: 12) {
                    Image(systemName: "clock.arrow.2.circlepath")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .frame(width: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("自动扫描")
                            .font(.callout.weight(.medium))
                        Text("接电且空闲时逐个检查普通媒体库，更新新文件和已完成的下载。离线的媒体库稍后重试。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("自动扫描", selection: $taskCenter.autoScanInterval) {
                        ForEach(AutoScanInterval.allCases) { opt in
                            Text(opt.label).tag(opt)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 112)
                }
                .padding(12)
                .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 10) {
                Text("清理与维护")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)

                actionRow(
                    icon: "sparkles",
                    title: "清理冗余缓存",
                    subtitle: "清理无效封面与临时字幕，并压缩数据库",
                    buttonTitle: "清理",
                    prominent: true
                ) {
                    let res = StorageManager.pruneOrphansAndOptimize(clearSubtitles: true, forceVacuum: true, database: library.activeDatabase)
                    refreshStats()
                    feedback = ("已清理 \(res.removedFiles) 个文件（释放 \(StorageStats.format(res.freedBytes))）", false)
                }

                actionRow(
                    icon: "photo.on.rectangle.angled",
                    title: "清空封面缓存",
                    subtitle: "清空后按需在后台重新生成",
                    buttonTitle: "清空",
                    prominent: false
                ) {
                    confirmClearThumbnails = true
                }

                actionRow(
                    icon: "clock.arrow.circlepath",
                    title: library.isPrivateMode ? "清理隐私观看进度" : "清理观看进度",
                    subtitle: "清除断点与已看状态，保留媒体库",
                    buttonTitle: "清理",
                    prominent: false
                ) {
                    confirmClearHistory = true
                }
            }
        }
    }

    // MARK: - Tab 2: Online Subtitles

    private var subtitlesTabView: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 12) {
                Label("在线字幕接口", systemImage: "captions.bubble")
                    .font(.headline)

                VStack(alignment: .leading, spacing: 5) {
                    Text("OpenSubtitles API Key")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    SecureField("opensubtitles.com（选填）", text: $openSubtitlesKey)
                        .textFieldStyle(.roundedBorder)
                }

                VStack(alignment: .leading, spacing: 5) {
                    Text("伪射手 Assrt Token")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    SecureField("assrt.net（选填）", text: $assrtToken)
                        .textFieldStyle(.roundedBorder)
                }

                HStack {
                    Text("仅加密保存在本机")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("保存") {
                        SubtitleService.openSubtitlesAPIKey = openSubtitlesKey
                        SubtitleService.assrtToken = assrtToken
                        feedback = ("字幕配置已保存", false)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(.top, 4)
            }
            .padding(16)
            .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(.white.opacity(0.1), lineWidth: 0.8))
        }
    }

    // MARK: - Tab 3: Security & About

    private var securityTabView: some View {
        VStack(alignment: .leading, spacing: 16) {
            if library.isPrivateMode {
                VStack(alignment: .leading, spacing: 10) {
                    Label("隐私空间", systemImage: "lock.shield.fill")
                        .font(.headline)
                        .foregroundStyle(Color.indigo.opacity(0.95))

                    actionRow(
                        icon: "clock.arrow.circlepath",
                        title: "清理观看进度",
                        subtitle: "清除隐私空间内全部播放断点与已看状态",
                        buttonTitle: "清理",
                        prominent: true
                    ) {
                        confirmClearHistory = true
                    }

                    actionRow(
                        icon: "key.fill",
                        title: "修改密码",
                        subtitle: "更新 4 位数字解锁密码",
                        buttonTitle: "修改",
                        prominent: false
                    ) {
                        showChangePinSheet = true
                    }

                    actionRow(
                        icon: "lock.fill",
                        title: "锁定",
                        subtitle: "立即锁定并返回普通模式 (⌘⇧L)",
                        buttonTitle: "锁定",
                        prominent: false
                    ) {
                        dismiss()
                        library.exitPrivateMode()
                    }

                    actionRow(
                        icon: "trash",
                        title: "重置隐私空间",
                        subtitle: "清空隐私空间内所有数据",
                        buttonTitle: "重置",
                        prominent: false
                    ) {
                        confirmResetPrivate = true
                    }
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                Text("关于 Lumina")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 10) {
                    versionPill("版本", "v\(AppVersions.appVersion)")
                    versionPill("数据库", "Schema v\(DatabaseManager.shared.currentSchemaVersion)")
                    versionPill("数据加密", "AES-256-GCM")
                    versionPill("网络协议", "SMB / WebDAV / FTP / NFS")
                }
            }
            .padding(16)
            .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(.white.opacity(0.1), lineWidth: 0.8))
        }
    }

    private func storageRow(title: String, detail: String, size: String) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout.weight(.medium))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text(size)
                .font(.callout.monospacedDigit())
                .foregroundStyle(.white.opacity(0.8))
        }
    }

    private func actionRow(
        icon: String,
        title: String,
        subtitle: String,
        buttonTitle: String,
        prominent: Bool,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(prominent ? .white : .secondary)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout.weight(.medium))
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }

            Spacer()

            if prominent {
                Button(buttonTitle, action: action)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            } else {
                Button(buttonTitle, action: action)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(12)
        .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func versionPill(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.caption.monospaced().weight(.medium)).foregroundStyle(.white.opacity(0.88))
        }
    }

    private func clearHistory(_ scope: String, includePrivate: Bool = false) {
        let cleared = library.clearActivePlaybackHistory(includeLockedPrivate: includePrivate)
        refreshStats()
        feedback = cleared ? ("已清理\(scope)观看进度", false) : (library.errorBanner ?? "清理失败，请重试", true)
    }

    private func refreshStats() {
        stats = StorageManager.inspectStorage(database: library.activeDatabase)
    }
}
