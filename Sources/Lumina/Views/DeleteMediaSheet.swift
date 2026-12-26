import SwiftUI

struct MediaDeleteRequest: Identifiable {
    let id = UUID()
    let title: String
    let items: [MediaItem]
    let onCompleted: (([UUID]) -> Void)?

    init(title: String, items: [MediaItem], onCompleted: (([UUID]) -> Void)? = nil) {
        self.title = title
        self.items = items
        self.onCompleted = onCompleted
    }
}

/// Jellyfin-style media deletion confirmation sheet.
/// Displays exact file path(s), total size, Local Trash vs NAS permanent delete warning,
/// live deletion progress, and inline per-file error feedback (e.g. NAS read-only permission).
struct DeleteMediaSheet: View {
    @EnvironmentObject private var library: LibraryManager
    @Environment(\.dismiss) private var dismiss

    let request: MediaDeleteRequest

    @State private var isDeleting = false
    @State private var failures: [LibraryManager.MediaDeleteFailure] = []
    @State private var completedDeletedCount: Int = 0
    @State private var didFinishWithFailures = false

    private var totalBytes: Int64 {
        request.items.reduce(0) { $0 + max(0, $1.fileSize) }
    }

    private var formattedTotalSize: String {
        ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
    }

    private var storageMix: (hasLocal: Bool, hasRemote: Bool) {
        var hasLocal = false
        var hasRemote = false
        for item in request.items {
            if let src = library.source(for: item) {
                if src.kind == .local {
                    hasLocal = true
                } else {
                    hasRemote = true
                }
            }
        }
        return (hasLocal, hasRemote)
    }

    private var consequenceText: String {
        let mix = storageMix
        if mix.hasLocal && !mix.hasRemote {
            return "以下本地文件将移至系统「废纸篓」，并同步从 Lumina 媒体库中移除。"
        } else if mix.hasRemote && !mix.hasLocal {
            return "以下文件将从 NAS 永久删除且无法恢复，同时从 Lumina 媒体库中移除。"
        } else {
            return "本地文件将移至系统「废纸篓」，NAS 远程文件将被永久删除且无法恢复，同时从媒体库中移除。"
        }
    }

    private var confirmButtonTitle: String {
        let mix = storageMix
        if mix.hasLocal && !mix.hasRemote {
            return request.items.count > 1 ? "移至废纸篓 (\(request.items.count))" : "移至废纸篓"
        }
        return request.items.count > 1 ? "永久删除 (\(request.items.count))" : "永久删除"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            // Header
            HStack(alignment: .top, spacing: 14) {
                ZStack {
                    Circle()
                        .fill(Color.red.opacity(0.18))
                        .frame(width: 42, height: 42)
                    Image(systemName: "trash.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(Color(red: 1.0, green: 0.36, blue: 0.34))
                }

                VStack(alignment: .leading, spacing: 5) {
                    Text(request.title)
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.white)
                    Text(consequenceText)
                        .font(.callout)
                        .foregroundStyle(.white.opacity(0.75))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }

            // Summary bar + Jellyfin-style exact file path list
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("将删除以下文件")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("共 \(request.items.count) 项 · \(formattedTotalSize)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.65))
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(request.items) { item in
                            let src = library.source(for: item)
                            HStack(alignment: .center, spacing: 8) {
                                Text(src?.kind.shortBadge ?? "文件")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.85))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(.white.opacity(0.10), in: Capsule())

                                Text(displayPath(for: item, source: src))
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.white.opacity(0.86))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .textSelection(.enabled)

                                Spacer(minLength: 6)

                                Text(item.formattedFileSize)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 3)
                        }
                    }
                    .padding(12)
                }
                .frame(maxHeight: min(CGFloat(max(1, request.items.count)) * 32 + 24, 210))
                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(.white.opacity(0.10), lineWidth: 0.7)
                )
            }

            // Inline error list if NAS rejected deletion (e.g. read-only account)
            if !failures.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        Text(completedDeletedCount > 0
                             ? "已删除 \(completedDeletedCount) 项，以下 \(failures.count) 项删除失败"
                             : "删除失败（共 \(failures.count) 项）")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color(red: 1.0, green: 0.45, blue: 0.43))
                    }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(failures) { fail in
                                Text("• \(fail.title)：\(fail.reason)")
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.85))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .frame(maxHeight: 96)
                }
                .padding(12)
                .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Color.red.opacity(0.32), lineWidth: 0.8)
                )
            }

            // Action row
            HStack(spacing: 10) {
                Spacer()
                if didFinishWithFailures {
                    Button {
                        dismiss()
                    } label: {
                        Text("关闭")
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 8)
                            .background(.white.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .pointingHandCursor()
                    .keyboardShortcut(.cancelAction)
                } else {
                    Button {
                        dismiss()
                    } label: {
                        Text("取消")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.white.opacity(0.85))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(.white.opacity(0.10), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .pointingHandCursor()
                    .keyboardShortcut(.cancelAction)
                    .disabled(isDeleting)

                    Button {
                        performDelete()
                    } label: {
                        HStack(spacing: 7) {
                            if isDeleting {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(.white)
                            } else {
                                Image(systemName: "trash")
                                    .font(.caption.weight(.semibold))
                            }
                            Text(isDeleting ? "正在删除..." : confirmButtonTitle)
                                .font(.callout.weight(.semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 8)
                        .background(Color.red.opacity(isDeleting ? 0.55 : 0.88), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .pointingHandCursor()
                    .disabled(isDeleting)
                }
            }
        }
        .padding(24)
        .frame(width: 520)
        .background(Color(red: 0.085, green: 0.09, blue: 0.115))
        .interactiveDismissDisabled(isDeleting)
    }

    private func displayPath(for item: MediaItem, source: MediaSource?) -> String {
        guard let source else { return item.relativePath }
        if source.kind == .local, let base = source.localPath {
            return URL(fileURLWithPath: base).appendingPathComponent(item.relativePath).path
        }
        return "\(source.name) / \(item.relativePath)"
    }

    private func performDelete() {
        guard !isDeleting else { return }
        isDeleting = true
        failures = []
        Task {
            let report = await library.deleteMediaItems(request.items)
            isDeleting = false
            completedDeletedCount = report.deletedIds.count
            if !report.deletedIds.isEmpty {
                request.onCompleted?(report.deletedIds)
            }
            if report.failures.isEmpty {
                dismiss()
            } else {
                failures = report.failures
                didFinishWithFailures = true
            }
        }
    }
}
