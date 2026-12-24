import SwiftUI

struct SettingsSheet: View {
    @EnvironmentObject private var library: LibraryManager
    @Environment(\.dismiss) private var dismiss

    @State private var stats = StorageStats()
    @State private var openSubtitlesKey = ""
    @State private var assrtToken = ""
    @State private var feedbackMessage: String?
    @State private var confirmClearThumbnails = false
    @State private var confirmClearHistory = false

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("存储、缓存与安全")
                        .font(.title2.weight(.semibold))
                    Text("本地索引、智能抽帧缓存与硬件绑定加密状态")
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
            .padding(.bottom, 16)

            Divider().opacity(0.25)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    // Storage breakdown card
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
                            title: "智能抽帧封面缓存",
                            detail: stats.orphanThumbnailCount > 0
                                ? "\(stats.thumbnailCount) 张（含 \(stats.orphanThumbnailCount) 张可清理冗余图）"
                                : "\(stats.thumbnailCount) 张（全部有效）",
                            size: StorageStats.format(stats.thumbnailBytes)
                        )
                        storageRow(
                            title: "SMB 外挂字幕临时缓存",
                            detail: "\(stats.subtitleCount) 个文件",
                            size: StorageStats.format(stats.subtitleBytes)
                        )
                        storageRow(
                            title: "加密索引数据库 (SQLite WAL)",
                            detail: "\(library.sources.count) 个媒体库 · \(library.items.count) 个视频",
                            size: StorageStats.format(stats.databaseBytes)
                        )
                    }
                    .padding(16)
                    .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(.white.opacity(0.1), lineWidth: 0.8))

                    // Cleanup actions
                    VStack(alignment: .leading, spacing: 10) {
                        Text("缓存清理与维护")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)

                        actionRow(
                            icon: "sparkles",
                            title: "一键清理冗余与压缩数据库（推荐）",
                            subtitle: "删除孤儿缩略图、清理外挂字幕临时缓存并执行 SQLite VACUUM，保留所有有效封面与播放进度",
                            buttonTitle: "立即清理",
                            prominent: true
                        ) {
                            let res = StorageManager.pruneOrphansAndOptimize(clearSubtitles: true)
                            refreshStats()
                            feedbackMessage = "已清理 \(res.removedFiles) 个冗余文件（释放 \(StorageStats.format(res.freedBytes))）并完成数据库压缩"
                        }

                        actionRow(
                            icon: "photo.on.rectangle.angled",
                            title: "清空全部封面缩略图缓存",
                            subtitle: "删除所有本地 16:9 封面图，并在后台按需重新智能抽帧",
                            buttonTitle: "清空封面",
                            prominent: false
                        ) {
                            confirmClearThumbnails = true
                        }

                        actionRow(
                            icon: "clock.arrow.circlepath",
                            title: "清除全部观看历史与断点进度",
                            subtitle: "清除已加密的播放位置与已看状态，保留媒体库和封面",
                            buttonTitle: "清除记录",
                            prominent: false
                        ) {
                            confirmClearHistory = true
                        }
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

                    // Online subtitle providers (stored encrypted in hardware-bound vault)
                    VStack(alignment: .leading, spacing: 10) {
                        Text("在线字幕源（应用本地加密保存，仅用于电影与剧集）")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)

                        VStack(alignment: .leading, spacing: 10) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("OpenSubtitles API Key（国际剧集 / 支持文件哈希精准匹配）")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                SecureField("选填，免费申请自 opensubtitles.com", text: $openSubtitlesKey)
                                    .textFieldStyle(.roundedBorder)
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                Text("伪射手 Assrt Token（中文双语 / 特效 ASS 字幕）")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                SecureField("选填，免费申请自 assrt.net", text: $assrtToken)
                                    .textFieldStyle(.roundedBorder)
                            }
                            HStack {
                                Spacer()
                                Button("保存字幕源配置") {
                                    SubtitleService.openSubtitlesAPIKey = openSubtitlesKey
                                    SubtitleService.assrtToken = assrtToken
                                    feedbackMessage = "在线字幕源凭据已加密保存"
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }
                        }
                        .padding(14)
                        .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }

                    // Version & Encryption Info
                    VStack(alignment: .leading, spacing: 8) {
                        Text("数据安全与架构版本")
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
                .padding(24)
            }
        }
        .frame(width: 560, height: 640)
        .background(Color(red: 0.085, green: 0.09, blue: 0.11))
        .onAppear {
            refreshStats()
            openSubtitlesKey = SubtitleService.openSubtitlesAPIKey
            assrtToken = SubtitleService.assrtToken
        }
        .confirmationDialog("确定清空全部封面缓存？", isPresented: $confirmClearThumbnails) {
            Button("清空并重新后台抽帧", role: .destructive) {
                StorageManager.clearAllThumbnails()
                library.reloadFromDatabase()
                library.startBackgroundProbing()
                refreshStats()
                feedbackMessage = "已清空全部封面缓存，正在后台按需重新智能抽帧"
            }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("确定清除全部观看历史？", isPresented: $confirmClearHistory) {
            Button("清除全部播放进度与已看状态", role: .destructive) {
                StorageManager.clearPlaybackHistory()
                library.reloadFromDatabase()
                refreshStats()
                feedbackMessage = "已清除全部加密播放记录"
            }
            Button("取消", role: .cancel) {}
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
        stats = StorageManager.inspectStorage()
    }
}
