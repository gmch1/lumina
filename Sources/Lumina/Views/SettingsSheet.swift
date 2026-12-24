import SwiftUI
import AppKit

struct SettingsSheet: View {
    @EnvironmentObject private var library: LibraryManager
    @ObservedObject private var remoteServer = RemoteWebServer.shared
    @Environment(\.dismiss) private var dismiss

    enum SettingsTab: String, CaseIterable, Identifiable {
        case remote = "网页服务"
        case storage = "存储与缓存"
        case subtitles = "字幕服务"
        case security = "安全与关于"

        var id: String { rawValue }
    }

    @State private var selectedTab: SettingsTab = .storage
    @State private var remotePortText = ""
    @State private var stats = StorageStats()
    @State private var openSubtitlesKey = ""
    @State private var assrtToken = ""
    @State private var feedbackMessage: String?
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
            : [.remote, .storage, .subtitles, .security]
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
                VStack(alignment: .leading, spacing: 3) {
                    Text(library.isPrivateMode ? "隐私空间偏好设置" : "偏好设置")
                        .font(.title2.weight(.semibold))
                    Text(library.isPrivateMode
                         ? "仅管理当前隐私空间的独立加密存储、观看进度与 4 位密码"
                         : "管理局域网网页服务、本地缓存、在线字幕源与端侧安全")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 24)
            .padding(.top, 22)
            .padding(.bottom, 14)

            Picker("", selection: $selectedTab) {
                ForEach(visibleTabs) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 24)
            .padding(.bottom, 16)
            .onChange(of: selectedTab) { _, _ in
                feedbackMessage = nil
            }

            Divider().opacity(0.25)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    switch selectedTab {
                    case .remote:
                        remoteAccessTabView
                    case .storage:
                        storageTabView
                    case .subtitles:
                        subtitlesTabView
                    case .security:
                        securityTabView
                    }

                    if let feedbackMessage {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                            Text(feedbackMessage)
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.9))
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.green.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
                    }
                }
                .padding(24)
            }
        }
        .frame(width: 590, height: 590)
        .background(Color(red: 0.085, green: 0.09, blue: 0.11))
        .onAppear {
            if library.isPrivateMode && selectedTab == .remote {
                selectedTab = .storage
            }
            refreshStats()
            remoteServer.refreshAddresses()
            remotePortText = "\(remoteServer.configuredPort)"
            openSubtitlesKey = SubtitleService.openSubtitlesAPIKey
            assrtToken = SubtitleService.assrtToken
        }
        .confirmationDialog("确定清空全部封面缓存？", isPresented: $confirmClearThumbnails) {
            Button("清空并在后台重新抽帧", role: .destructive) {
                StorageManager.clearAllThumbnails(database: library.activeDatabase)
                library.reloadFromDatabase()
                library.startBackgroundProbing()
                refreshStats()
                feedbackMessage = "已清空全部封面缓存，正在后台按需重新生成"
            }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog(library.isPrivateMode ? "确定清除隐私空间的观看进度？" : "选择要清理的观看进度范围", isPresented: $confirmClearHistory) {
            if library.isPrivateMode {
                Button("一键清理隐私观看进度", role: .destructive) {
                    library.clearActivePlaybackHistory(includeLockedPrivate: false)
                    refreshStats()
                    feedbackMessage = "已一键清理隐私空间全部观看进度"
                }
            } else {
                Button("仅清理普通空间观看进度", role: .destructive) {
                    library.clearActivePlaybackHistory(includeLockedPrivate: false)
                    refreshStats()
                    feedbackMessage = "已清除普通空间全部观看进度"
                }
                if PrivateSpaceManager.shared.isConfigured {
                    Button("同时清理全部空间进度（含隐私空间，无需解锁）", role: .destructive) {
                        library.clearActivePlaybackHistory(includeLockedPrivate: true)
                        refreshStats()
                        feedbackMessage = "已一键清理普通空间与隐私空间的全部观看进度"
                    }
                }
            }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("确定彻底重置并抹除隐私空间？", isPresented: $confirmResetPrivate) {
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
                feedbackMessage = "4 位数字密码已修改"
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
                            Text("局域网网页服务")
                                .font(.headline)
                            if remoteServer.isRunning {
                                Text("运行中 · IPv4")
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
                                }
                            }
                        }
                        Text("开启后，局域网内的 Windows 电脑、平板或手机无需安装客户端，直接打开浏览器即可浏览与播放本机影视库。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Toggle("", isOn: Binding(
                        get: { remoteServer.isEnabledPreference },
                        set: { enabled in
                            remoteServer.setEnabled(enabled)
                            feedbackMessage = enabled ? "局域网网页服务已开启（仅监听 IPv4）" : "局域网网页服务已关闭"
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                }

                Divider().opacity(0.2)

                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("服务运行时阻止 Mac 空闲休眠")
                            .font(.callout.weight(.medium))
                        Text("允许屏幕正常熄屏省电，仅保持系统与网络在线，避免其他设备观影中途断连（关闭网页服务或退出应用即自动恢复休眠）。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("", isOn: $remoteServer.preventSystemSleep)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }

                Divider().opacity(0.2)

                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("允许网页端通过 4 位密码解锁隐私空间")
                            .font(.callout.weight(.medium))
                        Text("浏览器端通过右上角钥匙图标输入 4 位密码进入，会话仅保存在当前标签页内存，关闭浏览器重进自动重新锁定。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("", isOn: $remoteServer.allowWebPrivateAccess)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }

                Divider().opacity(0.2)

                HStack(spacing: 12) {
                    Text("服务端口 (IPv4)")
                        .font(.callout.weight(.medium))
                    TextField("8096", text: $remotePortText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 92)
                    Button("应用端口") {
                        let parsed = Int(remotePortText.trimmingCharacters(in: .whitespaces)) ?? 8096
                        let clamped = min(max(parsed, 1024), 65535)
                        remotePortText = "\(clamped)"
                        remoteServer.configuredPort = clamped
                        remoteServer.restartWithConfiguredPort()
                        feedbackMessage = "网页服务端口已更新为 \(clamped)"
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Spacer()

                    Button {
                        remoteServer.refreshAddresses()
                    } label: {
                        Label("刷新 IP", systemImage: "arrow.clockwise")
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
                    Text("访问地址（在同局域网设备的浏览器中打开）")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)

                    if remoteServer.lanAddresses.isEmpty {
                        Text("未检测到活跃的局域网 IPv4 网卡，请检查 Wi-Fi 或以太网连接。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
                    } else {
                        ForEach(remoteServer.lanAddresses) { addr in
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
                                Button("复制地址") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(urlStr, forType: .string)
                                    feedbackMessage = "已复制 \(urlStr)"
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)

                                Button("打开网页") {
                                    if let u = URL(string: urlStr) {
                                        NSWorkspace.shared.open(u)
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }
                            .padding(12)
                            .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Label("说明与范围", systemImage: "info.circle")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                bulletRow("仅监听本机 IPv4 地址（不开启 IPv6），适合家庭与办公内网跨设备观影")
                bulletRow("普通影视库免登录直接访问；隐私空间在网页端同样需要 4 位数字密码单独解锁，各浏览器会话互相隔离，关闭浏览器自动锁定")
                bulletRow("浏览器无法直接解码的 MKV / HEVC / DTS 片源将自动由本机 Apple Silicon 硬件无损封装或实时转码，观看进度与 Mac 端双向同步")
            }
            .padding(16)
            .background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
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
                    title: "封面缩略图缓存",
                    detail: stats.orphanThumbnailCount > 0
                        ? "\(stats.thumbnailCount) 张（含 \(stats.orphanThumbnailCount) 张可清理冗余图）"
                        : "\(stats.thumbnailCount) 张（全部有效）",
                    size: StorageStats.format(stats.thumbnailBytes)
                )
                storageRow(
                    title: "临时外挂字幕缓存",
                    detail: "\(stats.tempSubtitleCount) 个临时转码副本（清理时自动释放）",
                    size: StorageStats.format(stats.tempSubtitleBytes)
                )
                storageRow(
                    title: "已保存字幕（在线下载 / 本地导入）",
                    detail: "\(stats.savedSubtitleCount) 个（常规清理不会误删）",
                    size: StorageStats.format(stats.savedSubtitleBytes)
                )
                storageRow(
                    title: "加密索引数据库 (SQLite WAL)",
                    detail: photoCount > 0
                        ? "\(library.sources.count) 个媒体库 · \(videoCount) 视频 · \(photoCount) 照片"
                        : "\(library.sources.count) 个媒体库 · \(videoCount) 个视频",
                    size: StorageStats.format(stats.databaseBytes)
                )
            }
            .padding(16)
            .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(.white.opacity(0.1), lineWidth: 0.8))

            VStack(alignment: .leading, spacing: 10) {
                Text("清理与维护")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)

                actionRow(
                    icon: "sparkles",
                    title: "一键清理冗余并压缩数据库（推荐）",
                    subtitle: "清理孤儿封面图与临时字幕副本并执行 VACUUM，保留有效封面、已下载字幕与播放进度",
                    buttonTitle: "立即清理",
                    prominent: true
                ) {
                    let res = StorageManager.pruneOrphansAndOptimize(clearSubtitles: true, database: library.activeDatabase)
                    refreshStats()
                    feedbackMessage = "已清理 \(res.removedFiles) 个冗余文件（释放 \(StorageStats.format(res.freedBytes))）并完成数据库压缩"
                }

                actionRow(
                    icon: "photo.on.rectangle.angled",
                    title: library.isPrivateMode ? "清空隐私空间加密封面缓存" : "清空全部封面缩略图缓存",
                    subtitle: "删除所有本地封面图，并在后台按需重新抽帧生成",
                    buttonTitle: "清空封面",
                    prominent: false
                ) {
                    confirmClearThumbnails = true
                }

                actionRow(
                    icon: "clock.arrow.circlepath",
                    title: library.isPrivateMode ? "一键清理隐私空间观看进度" : "清除全部观看历史与断点进度",
                    subtitle: library.isPrivateMode
                        ? "仅清除隐私空间内的播放进度与已看状态，保留媒体库和封面（不影响普通空间）"
                        : "清除已加密的播放进度与已看状态，保留媒体库与封面",
                    buttonTitle: library.isPrivateMode ? "一键清理" : "清除记录",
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
                Label("在线字幕接口配置", systemImage: "captions.bubble")
                    .font(.headline)

                VStack(alignment: .leading, spacing: 5) {
                    Text("OpenSubtitles API Key（国际影视 · 支持 64KB 文件哈希精准匹配）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    SecureField("选填，免费申请自 opensubtitles.com", text: $openSubtitlesKey)
                        .textFieldStyle(.roundedBorder)
                }

                VStack(alignment: .leading, spacing: 5) {
                    Text("伪射手 Assrt Token（中文双语 · 特效 ASS 字幕）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    SecureField("选填，免费申请自 assrt.net", text: $assrtToken)
                        .textFieldStyle(.roundedBorder)
                }

                HStack {
                    Text("API Key 经硬件绑定 AES-256-GCM 加密后仅保存在本机")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("保存配置") {
                        SubtitleService.openSubtitlesAPIKey = openSubtitlesKey
                        SubtitleService.assrtToken = assrtToken
                        feedbackMessage = "在线字幕服务配置已加密保存"
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(.top, 4)
            }
            .padding(16)
            .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(.white.opacity(0.1), lineWidth: 0.8))

            VStack(alignment: .leading, spacing: 8) {
                Label("字幕匹配与隐私规则", systemImage: "lock.shield")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                bulletRow("播放时自动扫描同目录及 Subs / Subtitles / 字幕 子目录的外挂字幕")
                bulletRow("自动识别 GB18030 / GBK / Big5 / UTF-16 编码并转为 UTF-8，彻底消除中文乱码")
                bulletRow("下载或导入的字幕仅存在本机应用目录，绝不向 NAS 写入或修改任何文件")
                bulletRow("「家庭视频与照片」媒体库严格离线隔离，永不触发任何在线字幕搜索")
            }
            .padding(16)
            .background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    // MARK: - Tab 3: Security & About

    private var securityTabView: some View {
        VStack(alignment: .leading, spacing: 16) {
            if library.isPrivateMode {
                VStack(alignment: .leading, spacing: 10) {
                    Label("隐私空间管理（已解锁 · 不限时）", systemImage: "lock.shield.fill")
                        .font(.headline)
                        .foregroundStyle(Color.indigo.opacity(0.95))

                    actionRow(
                        icon: "clock.arrow.circlepath",
                        title: "一键清理隐私观看进度",
                        subtitle: "立即抹除隐私空间内所有播放断点与已看状态，不影响普通空间",
                        buttonTitle: "一键清理",
                        prominent: true
                    ) {
                        library.clearActivePlaybackHistory()
                        refreshStats()
                        feedbackMessage = "已一键清理隐私空间全部观看进度"
                    }

                    actionRow(
                        icon: "key.fill",
                        title: "修改 4 位数字密码",
                        subtitle: "重新封装隐私主密钥，无需重新加密媒体库与封面",
                        buttonTitle: "修改密码",
                        prominent: false
                    ) {
                        showChangePinSheet = true
                    }

                    actionRow(
                        icon: "lock.fill",
                        title: "立即锁定并退出隐私空间",
                        subtitle: "销毁内存密钥与封面缓存，立即切回普通模式（快捷键 ⌘⇧L）",
                        buttonTitle: "立即锁定",
                        prominent: false
                    ) {
                        dismiss()
                        library.exitPrivateMode()
                    }

                    actionRow(
                        icon: "trash",
                        title: "重置并清空隐私空间",
                        subtitle: "永久删除整个隐私数据库与加密封面（不影响普通空间）",
                        buttonTitle: "重置空间",
                        prominent: false
                    ) {
                        confirmResetPrivate = true
                    }
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                Label("端侧隐私与零挂载架构", systemImage: "checkmark.shield.fill")
                    .font(.headline)
                    .foregroundStyle(.white)
                bulletRow("所有 NAS 凭据、播放进度与敏感路径均使用硬件 UUID 派生密钥 (HKDF-SHA256) + AES-256-GCM 加密存储")
                bulletRow("应用独立维护加密保险库，不触发 macOS 钥匙串授权弹窗，磁盘不留明文密钥文件")
                bulletRow("SMB / WebDAV / FTPS / FTP / NFS 全程在应用用户态直连，绝不在访达挂载任何网络卷")
                bulletRow("本地码率转码与时间轴修复流完全在内存环形缓存中运行，零 SSD 写放大")
            }
            .padding(16)
            .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(.white.opacity(0.1), lineWidth: 0.8))

            VStack(alignment: .leading, spacing: 10) {
                Text("架构与数据版本")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 10) {
                    versionPill("应用版本", "v\(AppVersions.appVersion)")
                    versionPill("数据库 Schema", "v\(DatabaseManager.shared.currentSchemaVersion)")
                    versionPill("刮削规则版本", "v\(AppVersions.scraperVersion)")
                    versionPill("抽帧算法版本", "v\(AppVersions.thumbnailVersion)")
                    versionPill("凭据加密信封", "v\(AppVersions.vaultFormatVersion) · AES-256-GCM")
                    versionPill("密钥派生", "HKDF + 硬件 UUID")
                }
            }
            .padding(16)
            .background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    private func bulletRow(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(.white.opacity(0.45))
                .frame(width: 4, height: 4)
                .padding(.top, 6)
            Text(text)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.8))
                .fixedSize(horizontal: false, vertical: true)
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

    private func refreshStats() {
        stats = StorageManager.inspectStorage(database: library.activeDatabase)
    }
}
