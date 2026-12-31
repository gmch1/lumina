import Foundation
import Darwin

enum AutoScanInterval: Int, CaseIterable, Identifiable {
    case off = 0
    case every5Min = 5
    case every15Min = 15
    case every30Min = 30
    case every60Min = 60

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .off: return "关闭"
        case .every5Min: return "每 5 分钟"
        case .every15Min: return "每 15 分钟"
        case .every30Min: return "每 30 分钟"
        case .every60Min: return "每小时"
        }
    }
}

struct LuminaTaskRecord: Identifiable, Hashable {
    enum Kind: String, Hashable {
        case scan = "扫描媒体库"
        case scrape = "更新媒体信息"
        case forceScrape = "重新生成媒体信息"
        case probe = "媒体解析与封面"

        var shortLabel: String {
            switch self {
            case .scan: return "扫描"
            case .scrape: return "更新"
            case .forceScrape: return "重新生成"
            case .probe: return "解析"
            }
        }
    }

    enum Status: String, Hashable {
        case queued
        case running
        case completed
        case cancelled
        case failed
    }

    let id: UUID
    let kind: Kind
    var title: String
    let isPrivate: Bool
    var status: Status
    var completedUnits: Int = 0
    var totalUnits: Int = 0
    var failedUnits: Int = 0
    var currentDetail: String = ""
    let createdAt: Date
    var startedAt: Date?
    var finishedAt: Date?

    var progress: Double? {
        guard totalUnits > 0 else { return nil }
        return min(max(Double(completedUnits) / Double(totalUnits), 0), 1)
    }

    var isActive: Bool {
        status == .running || status == .queued
    }

    var statusLabel: String {
        switch status {
        case .queued: return "排队中"
        case .running:
            return totalUnits > 0 ? "\(completedUnits)/\(totalUnits)" : "进行中"
        case .completed:
            return failedUnits > 0 ? "完成（\(failedUnits) 项异常）" : "已完成"
        case .cancelled: return "已取消"
        case .failed: return "失败"
        }
    }
}

struct SystemResourceSnapshot {
    let appMemoryBytes: UInt64
    let systemTotalMemoryBytes: UInt64
    let networkBytesPerSec: Double
    let activeTranscodes: Int
    let pooledSMBHandles: Int
    let activeSeekExtracts: Int
    let isOnACPower: Bool
    let isLowPowerMode: Bool
    let isPreventingSleep: Bool
    let webServerRunning: Bool
    let webServerPort: UInt16

    var appMemoryFormatted: String {
        ByteCountFormatter.string(fromByteCount: Int64(appMemoryBytes), countStyle: .memory)
    }

    var systemMemoryFormatted: String {
        ByteCountFormatter.string(fromByteCount: Int64(systemTotalMemoryBytes), countStyle: .memory)
    }

    var networkSpeedFormatted: String {
        if networkBytesPerSec < 1024 { return "空闲" }
        if networkBytesPerSec >= 1024 * 1024 {
            return String(format: "%.1f MB/s", networkBytesPerSec / (1024 * 1024))
        }
        return String(format: "%.0f KB/s", networkBytesPerSec / 1024)
    }

    var transcodeLabel: String {
        activeTranscodes > 0 ? "\(activeTranscodes) 路运行中" : "空闲"
    }

    var webServiceLabel: String {
        webServerRunning ? ":\(webServerPort)" : "未开启"
    }

    var powerLabel: String {
        if isLowPowerMode { return "低电量" }
        if !isOnACPower { return "电池" }
        return isPreventingSleep ? "插电 · 防休眠" : "插电"
    }
}

/// Space-isolated background task coordinator, on-demand memory monitor, and optional AC-only auto-scanner.
/// - Zero background CPU overhead when Console UI is closed (resources are sampled strictly on demand).
/// - Private Space tasks are stored separately and wiped instantaneously upon lock.
@MainActor
final class BackgroundTaskCenter: ObservableObject {
    static let shared = BackgroundTaskCenter()

    private static let autoScanKey = "lumina.autoscan.intervalMinutes"

    // Last scan result only. No background polling, paths or credentials.
    @Published private(set) var scanWarnings: [String: String] = [:]

    func clearScanWarning(sourceID: UUID) {
        schedule.remove(sourceID)
        let key = sourceID.uuidString
        if scanWarnings[key] != nil { scanWarnings[key] = nil }
    }

    func recordScan(_ source: MediaSource, error: Error?) {
        schedule.record(source.id, failed: error != nil)
        if error == nil { DLNAHost.shared.refreshNextEpisode(sourceID: source.id) }
        guard source.kind != .local else { return }
        let key = source.id.uuidString
        guard let error else {
            if scanWarnings[key] != nil { scanWarnings[key] = nil }
            return
        }
        let message = error.localizedDescription.lowercased()
        if ["登录", "密码", "认证", "401", "authentication"].contains(where: { message.contains($0) }) {
            scanWarnings[key] = "登录失败，请检查账号和密码"
        } else if ["无权", "权限", "拒绝访问", "403", "permission"].contains(where: { message.contains($0) }) {
            scanWarnings[key] = "没有读取权限"
        } else if ["不存在", "找不到", "404", "no such file"].contains(where: { message.contains($0) }) {
            scanWarnings[key] = "找不到共享目录，请检查路径"
        } else if ["连接", "超时", "网络", "无法访问", "timeout", "offline"].contains(where: { message.contains($0) }) {
            scanWarnings[key] = "连接失败，请检查 NAS 和网络"
        } else {
            scanWarnings[key] = "上次扫描失败，请重新扫描"
        }
    }

    @Published private(set) var normalTasks: [LuminaTaskRecord] = []
    @Published private(set) var privateTasks: [LuminaTaskRecord] = []
    @Published var autoScanInterval: AutoScanInterval {
        didSet {
            UserDefaults.standard.set(autoScanInterval.rawValue, forKey: Self.autoScanKey)
            rescheduleAutoScanTimer()
        }
    }

    // A scan, its reload and its probes share a cancellation flag even in the gaps
    // where none of them has a registered task. A new user action gets a fresh flag.
    private var normalCancellation = AtomicFlag()
    private var privateCancellation = AtomicFlag()

    func cancellationFlag(isPrivate: Bool) -> AtomicFlag {
        isPrivate ? privateCancellation : normalCancellation
    }

    private func invalidateWork(isPrivate: Bool) {
        cancellationFlag(isPrivate: isPrivate).set()
        if isPrivate { privateCancellation = AtomicFlag() }
        else { normalCancellation = AtomicFlag() }
    }

    private var cancelHandlers: [UUID: () -> Void] = [:]
    private var schedule = ScanSchedule()
    private var autoScanTimer: Timer?
    private weak var attachedLibrary: LibraryManager?

    private init() {
        let saved = UserDefaults.standard.integer(forKey: Self.autoScanKey)
        self.autoScanInterval = AutoScanInterval(rawValue: saved) ?? .off
    }

    func attach(library: LibraryManager) {
        self.attachedLibrary = library
        rescheduleAutoScanTimer()
    }

    func tasks(isPrivate: Bool) -> [LuminaTaskRecord] {
        isPrivate ? privateTasks : normalTasks
    }

    func activeTask(isPrivate: Bool) -> LuminaTaskRecord? {
        let list = tasks(isPrivate: isPrivate)
        return list.first(where: { $0.status == .running }) ?? list.first(where: { $0.status == .queued })
    }

    func hasActiveTasks(isPrivate: Bool) -> Bool {
        tasks(isPrivate: isPrivate).contains(where: \.isActive)
    }

    @discardableResult
    func registerTask(
        id: UUID = UUID(),
        kind: LuminaTaskRecord.Kind,
        title: String,
        isPrivate: Bool,
        status: LuminaTaskRecord.Status = .running,
        totalUnits: Int = 0,
        detail: String = "",
        onCancel: (() -> Void)? = nil
    ) -> UUID {
        let now = Date()
        let record = LuminaTaskRecord(
            id: id,
            kind: kind,
            title: title,
            isPrivate: isPrivate,
            status: status,
            completedUnits: 0,
            totalUnits: totalUnits,
            failedUnits: 0,
            currentDetail: detail,
            createdAt: now,
            startedAt: status == .running ? now : nil,
            finishedAt: nil
        )
        if let onCancel {
            cancelHandlers[record.id] = onCancel
        }
        mutateList(isPrivate: isPrivate) { list in
            list.insert(record, at: 0)
            pruneHistory(&list)
        }
        return record.id
    }

    func updateTask(
        id: UUID,
        isPrivate: Bool,
        status: LuminaTaskRecord.Status? = nil,
        completedUnits: Int? = nil,
        totalUnits: Int? = nil,
        failedUnits: Int? = nil,
        detail: String? = nil
    ) {
        mutateList(isPrivate: isPrivate) { list in
            guard let idx = list.firstIndex(where: { $0.id == id }) else { return }
            if let status {
                list[idx].status = status
                if status == .running && list[idx].startedAt == nil {
                    list[idx].startedAt = Date()
                }
            }
            if let completedUnits { list[idx].completedUnits = completedUnits }
            if let totalUnits { list[idx].totalUnits = totalUnits }
            if let failedUnits { list[idx].failedUnits = failedUnits }
            if let detail { list[idx].currentDetail = detail }
        }
    }

    func finishTask(
        id: UUID,
        isPrivate: Bool,
        status: LuminaTaskRecord.Status = .completed,
        detail: String? = nil
    ) {
        cancelHandlers.removeValue(forKey: id)
        mutateList(isPrivate: isPrivate) { list in
            guard let idx = list.firstIndex(where: { $0.id == id }) else { return }
            list[idx].status = status
            list[idx].finishedAt = Date()
            if let detail { list[idx].currentDetail = detail }
            if status == .completed && list[idx].totalUnits > 0 {
                list[idx].completedUnits = list[idx].totalUnits
            }
            pruneHistory(&list)
        }
    }

    func cancelActiveTasks(isPrivate: Bool) {
        invalidateWork(isPrivate: isPrivate)
        let activeIds = tasks(isPrivate: isPrivate).filter(\.isActive).map(\.id)
        for id in activeIds {
            let handler = cancelHandlers.removeValue(forKey: id)
            handler?()
        }
        mutateList(isPrivate: isPrivate) { list in
            for idx in list.indices where list[idx].isActive {
                list[idx].status = .cancelled
                list[idx].finishedAt = Date()
                list[idx].currentDetail = "已取消"
            }
        }
    }

    func clearCompletedHistory(isPrivate: Bool) {
        mutateList(isPrivate: isPrivate) { list in
            list.removeAll { !$0.isActive }
        }
    }

    func purgePrivateTasks() {
        invalidateWork(isPrivate: true)
        let privIds = privateTasks.map(\.id)
        for id in privIds {
            let handler = cancelHandlers.removeValue(forKey: id)
            handler?()
        }
        privateTasks.removeAll()
    }

    func handleSystemWillSleep() {
        cancelActiveTasks(isPrivate: false)
        cancelActiveTasks(isPrivate: true)
    }

    // MARK: - On-Demand System & Memory Telemetry

    nonisolated static func currentAppFootprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<natural_t>.stride)
        let kr: kern_return_t = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        if kr == KERN_SUCCESS && info.phys_footprint > 0 {
            return info.phys_footprint
        }
        return info.resident_size
    }

    func sampleResources(isPrivate: Bool) -> SystemResourceSnapshot {
        let power = PowerStateMonitor.shared
        let web = RemoteWebServer.shared
        let totalTranscodes = SMBStreamingServer.shared.activeTranscodeCount(includePrivate: isPrivate)
            + web.activeTranscodeCount(includePrivate: isPrivate)
        return SystemResourceSnapshot(
            appMemoryBytes: Self.currentAppFootprintBytes(),
            systemTotalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
            networkBytesPerSec: SMBStreamingServer.shared.currentTransferBytesPerSec(),
            activeTranscodes: totalTranscodes,
            pooledSMBHandles: SMBStreamingServer.shared.pooledSMBHandleCount(),
            activeSeekExtracts: SeekThumbnailService.shared.activeExtractionCount(),
            isOnACPower: power.isOnACPower,
            isLowPowerMode: power.isLowPowerMode,
            isPreventingSleep: web.isPreventingSleep,
            webServerRunning: web.isRunning,
            webServerPort: web.activePort
        )
    }

    /// Releases non-essential in-memory caches immediately without touching SSD or interrupting playback.
    func trimMemoryCaches(isPrivate: Bool) {
        if isPrivate {
            PrivateThumbnailCache.shared.clear()
            SubtitleService.purgePrivateCache()
        } else {
            ThumbnailMemoryCache.shared.clear()
        }
        SeekThumbnailService.shared.trimMemoryCache(isPrivate: isPrivate)
        SMBStreamingServer.shared.trimMemoryCaches(isPrivate: isPrivate)
    }

    // MARK: - Optional AC-Only Incremental Auto-Scan

    private func rescheduleAutoScanTimer() {
        autoScanTimer?.invalidate()
        autoScanTimer = nil
        guard autoScanInterval != .off else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.triggerScheduledIncrementalScanIfEligible()
            }
        }
        timer.tolerance = 10
        autoScanTimer = timer
    }

    private func triggerScheduledIncrementalScanIfEligible() {
        let power = PowerStateMonitor.shared
        guard PowerStateMonitor.shouldAllowBackgroundWork(
            isOnACPower: power.isOnACPower,
            isLowPowerMode: power.isLowPowerMode,
            isSystemSleeping: power.isSystemSleeping
        ) else { return }
        guard let lib = attachedLibrary, !lib.isPrivateMode, !lib.sources.isEmpty, !hasActiveTasks(isPrivate: false) else {
            return
        }
        guard !PlaybackClaims.shared.recentlyPlaying, DLNAHost.shared.activeID == nil,
              !lib.isScanning, let source = lib.sources.filter({
                  schedule.due($0.id, lastScan: $0.lastScannedAt, minutes: autoScanInterval.rawValue)
              }).min(by: { schedule.lastChecked($0.id, lastScan: $0.lastScannedAt) < schedule.lastChecked($1.id, lastScan: $1.lastScannedAt) })
        else { return }
        lib.scheduleScan(source)
    }

    private func mutateList(isPrivate: Bool, _ mutate: (inout [LuminaTaskRecord]) -> Void) {
        if isPrivate {
            mutate(&privateTasks)
        } else {
            mutate(&normalTasks)
        }
    }

    private func pruneHistory(_ list: inout [LuminaTaskRecord]) {
        let maxHistory = 12
        if list.count > maxHistory {
            let active = list.filter(\.isActive)
            let finished = Array(list.filter { !$0.isActive }.prefix(max(0, maxHistory - active.count)))
            list = active + finished
        }
    }
}
