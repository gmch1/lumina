import SwiftUI

/// Lightweight Console / Activity Monitor popover for Lumina Mac UI.
/// Samples memory & runtime telemetry strictly while visible (zero background overhead when closed).
struct ConsolePopoverView: View {
    @EnvironmentObject private var library: LibraryManager
    @ObservedObject private var taskCenter = BackgroundTaskCenter.shared

    @State private var resources: SystemResourceSnapshot?
    @State private var sampleTimer: Timer?
    @State private var trimFeedback: String?

    private var spaceTasks: [LuminaTaskRecord] {
        taskCenter.tasks(isPrivate: library.isPrivateMode)
    }

    private var activeTasks: [LuminaTaskRecord] {
        spaceTasks.filter(\.isActive)
    }

    private var finishedTasks: [LuminaTaskRecord] {
        Array(spaceTasks.filter { !$0.isActive }.prefix(6))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Header
            HStack {
                HStack(spacing: 6) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(library.isPrivateMode ? Color.indigo : Color.cyan)
                    Text(library.isPrivateMode ? "控制台 · 隐私空间" : "控制台")
                        .font(.headline)
                }
                Spacer()
                if let feedback = trimFeedback {
                    Text(feedback)
                        .font(.caption2)
                        .foregroundStyle(.green)
                        .transition(.opacity)
                }
            }

            // Section 1: Memory & Network Runtime
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("内存占用")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(resources?.appMemoryFormatted ?? "—")
                            .font(.title3.monospacedDigit().weight(.bold))
                            .foregroundStyle(.white)
                    }
                    Spacer()
                    Button {
                        taskCenter.trimMemoryCaches(isPrivate: library.isPrivateMode)
                        refreshResources()
                        withAnimation(.easeOut(duration: 0.15)) {
                            trimFeedback = "已释放缓存"
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                            withAnimation(.easeOut(duration: 0.2)) { trimFeedback = nil }
                        }
                    } label: {
                        Text("释放缓存")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(.white.opacity(0.11), in: Capsule())
                            .overlay(Capsule().stroke(.white.opacity(0.15), lineWidth: 0.7))
                    }
                    .buttonStyle(.plain)
                    .pointingHandCursor()
                }

                // Memory bar relative to 1 GB comfortable budget
                if let res = resources {
                    let ratio = min(1.0, Double(res.appMemoryBytes) / Double(1024 * 1024 * 1024))
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(.white.opacity(0.1))
                            Capsule()
                                .fill(ratio > 0.75 ? Color.orange : Color.cyan.opacity(0.85))
                                .frame(width: max(6, geo.size.width * ratio))
                        }
                    }
                    .frame(height: 4)

                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                        metricChip(label: "网络速率", value: res.networkSpeedFormatted, highlight: res.networkBytesPerSec >= 1024)
                        metricChip(label: "硬件转码", value: res.transcodeLabel, highlight: res.activeTranscodes > 0)
                        metricChip(label: "网页服务", value: res.webServiceLabel, highlight: res.webServerRunning)
                        metricChip(label: "电源策略", value: res.powerLabel, highlight: false)
                    }
                }
            }
            .padding(12)
            .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(.white.opacity(0.1), lineWidth: 0.7))

            // Section 2: Task Queue
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("任务队列")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if !activeTasks.isEmpty {
                        Button("取消") {
                            taskCenter.cancelActiveTasks(isPrivate: library.isPrivateMode)
                        }
                        .buttonStyle(.plain)
                        .pointingHandCursor()
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.orange)
                    } else if !finishedTasks.isEmpty {
                        Button("清空") {
                            taskCenter.clearCompletedHistory(isPrivate: library.isPrivateMode)
                        }
                        .buttonStyle(.plain)
                        .pointingHandCursor()
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                }

                if spaceTasks.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle")
                            .foregroundStyle(.white.opacity(0.35))
                        Text("当前无运行任务")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                } else {
                    ScrollView {
                        VStack(spacing: 8) {
                            ForEach(activeTasks) { task in
                                activeTaskRow(task)
                            }
                            ForEach(finishedTasks) { task in
                                finishedTaskRow(task)
                            }
                        }
                    }
                    .frame(maxHeight: 220)
                }
            }

            // Quick Actions Footer
            HStack(spacing: 8) {
                Button {
                    library.rescanAll()
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                        .font(.caption.weight(.medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .pointingHandCursor()
                .disabled(library.sources.isEmpty)

                Button {
                    library.scrapeAll(forceRefresh: false)
                } label: {
                    Label("更新媒体信息", systemImage: "sparkles")
                        .font(.caption.weight(.medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .pointingHandCursor()
                .disabled(library.sources.isEmpty)
            }
        }
        .padding(16)
        .frame(width: 348)
        .onAppear {
            refreshResources()
            sampleTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { _ in
                Task { @MainActor in
                    refreshResources()
                }
            }
        }
        .onDisappear {
            sampleTimer?.invalidate()
            sampleTimer = nil
        }
    }

    private func refreshResources() {
        resources = taskCenter.sampleResources(isPrivate: library.isPrivateMode)
    }

    private func metricChip(label: String, value: String, highlight: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundStyle(highlight ? Color.cyan : .white.opacity(0.9))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func activeTaskRow(_ task: LuminaTaskRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text(task.title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Spacer()
                Text(task.statusLabel)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.cyan)
            }
            if let prog = task.progress {
                ProgressView(value: prog)
                    .progressViewStyle(.linear)
                    .tint(.cyan)
            }
            if !task.currentDetail.isEmpty {
                Text(task.currentDetail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(10)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.cyan.opacity(0.28), lineWidth: 0.7))
    }

    private func finishedTaskRow(_ task: LuminaTaskRecord) -> some View {
        HStack(spacing: 8) {
            Image(systemName: task.status == .completed ? "checkmark.circle.fill" : (task.status == .failed ? "exclamationmark.triangle.fill" : "minus.circle.fill"))
                .font(.caption)
                .foregroundStyle(task.status == .completed ? Color.green.opacity(0.85) : (task.status == .failed ? Color.orange : Color.secondary))
            VStack(alignment: .leading, spacing: 1) {
                Text(task.title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.88))
                    .lineLimit(1)
                if !task.currentDetail.isEmpty {
                    Text(task.currentDetail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            Text(task.statusLabel)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}
