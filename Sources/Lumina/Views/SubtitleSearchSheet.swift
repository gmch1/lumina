import SwiftUI
import AppKit

/// Online subtitle search (OpenSubtitles v1 + Assrt 伪射手) & local .srt/.ass/.zip importer.
struct SubtitleSearchSheet: View {
    @EnvironmentObject private var library: LibraryManager
    @Environment(\.dismiss) private var dismiss

    let item: MediaItem
    let onSubtitleInstalled: (URL) -> Void

    @State private var query = ""
    @State private var movieHash: String?
    @State private var isComputingHash = false
    @State private var isSearching = false
    @State private var downloadingId: String?
    @State private var results: [OnlineSubtitleCandidate] = []
    @State private var errorMessage: String?
    @State private var statusMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("搜索字幕")
                        .font(.title3.weight(.semibold))
                    Text(item.title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .pointingHandCursor()
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 22)
            .padding(.top, 20)
            .padding(.bottom, 14)

            // Search bar + hash match + local import
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    TextField("输入片名 / 英文名搜索字幕...", text: $query)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { runSearch(useHash: false) }

                    Button {
                        runSearch(useHash: false)
                    } label: {
                        Label("搜索", systemImage: "magnifyingglass")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isSearching)

                    Button {
                        runSearch(useHash: true)
                    } label: {
                        HStack(spacing: 4) {
                            if isComputingHash { ProgressView().controlSize(.mini) }
                            Text("哈希匹配")
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(isSearching || isComputingHash)
                    .help("按文件哈希精准匹配")
                }

                HStack {
                    if let hash = movieHash {
                        Text("哈希: \(hash)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    } else {
                        Text("在偏好设置中配置 OpenSubtitles / 伪射手 Key")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        importLocalSubtitleFile()
                    } label: {
                        Label("导入本地...", systemImage: "doc.badge.plus")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 22)
            .padding(.bottom, 14)

            Divider().opacity(0.25)

            // Results area
            Group {
                if isSearching {
                    VStack(spacing: 12) {
                        ProgressView().controlSize(.regular)
                        Text("正在搜索匹配字幕...")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorMessage {
                    VStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.title2)
                            .foregroundStyle(.orange)
                        Text(errorMessage)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 420)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding()
                } else if results.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "captions.bubble")
                            .font(.system(size: LuminaUI.Icon.empty, weight: .light))
                            .foregroundStyle(.white.opacity(0.3))
                        Text(statusMessage ?? "输入片名搜索，或导入本地字幕文件")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 400)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding()
                } else {
                    List(results) { sub in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    if sub.isHashMatch {
                                        Text("哈希精确匹配")
                                            .font(.caption2.weight(.bold))
                                            .foregroundStyle(.black)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.green, in: Capsule())
                                    }
                                    Text(sub.provider)
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(.white.opacity(0.14), in: Capsule())
                                    Text(sub.language)
                                        .font(.caption2)
                                        .foregroundStyle(.cyan)
                                    Text(sub.format)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Text(sub.title)
                                    .font(.callout)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Button {
                                downloadSubtitle(sub)
                            } label: {
                                if downloadingId == sub.id {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Text("下载并使用")
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(downloadingId != nil)
                        }
                        .padding(.vertical, 4)
                    }
                    .listStyle(.inset)
                    .luminaOverlayScrollbar()
                }
            }
        }
        .frame(width: 600, height: 470)
        .background(Color(red: 0.085, green: 0.09, blue: 0.11))
        .onAppear {
            if let sec = item.secondaryTitle, !sec.isEmpty {
                query = "\(item.seriesName ?? item.title) \(sec)"
            } else {
                query = item.seriesName ?? item.title
            }
        }
    }

    private func runSearch(useHash: Bool) {
        errorMessage = nil
        statusMessage = nil
        isSearching = true

        Task {
            var computedHash = movieHash
            if useHash && computedHash == nil, let src = library.source(for: item) {
                isComputingHash = true
                let access = library.remoteAccess(for: src)
                let targetItem = item
                let isPriv = library.isPrivateMode
                computedHash = await Task.detached(priority: .userInitiated) {
                    SubtitleService.computeMovieHash(item: targetItem, access: access, isPrivate: isPriv)
                }.value
                movieHash = computedHash
                isComputingHash = false
            }

            do {
                let found = try await SubtitleService.searchOnline(
                    query: query,
                    item: item,
                    movieHash: useHash ? computedHash : nil
                )
                results = found
                if found.isEmpty {
                    statusMessage = "未找到匹配字幕，请尝试精简关键词"
                }
            } catch {
                errorMessage = error.localizedDescription
            }
            isSearching = false
        }
    }

    private func downloadSubtitle(_ candidate: OnlineSubtitleCandidate) {
        downloadingId = candidate.id
        errorMessage = nil
        Task {
            do {
                let saved = try await SubtitleService.downloadAndInstall(candidate: candidate, for: item)
                onSubtitleInstalled(URL(fileURLWithPath: saved.localPath))
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
            downloadingId = nil
        }
    }

    private func importLocalSubtitleFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "导入字幕"
        if panel.runModal() == .OK, let url = panel.url {
            do {
                let raw = try Data(contentsOf: url)
                let saved = try SubtitleService.installSubtitleBytes(
                    raw,
                    suggestedFileName: url.lastPathComponent,
                    language: "本地导入",
                    provider: "本地导入",
                    for: item
                )
                onSubtitleInstalled(URL(fileURLWithPath: saved.localPath))
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
