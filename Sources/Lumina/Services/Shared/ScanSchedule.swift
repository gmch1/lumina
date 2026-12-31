import Foundation

/// The last successful scan is persisted by the existing source transaction.
/// Backoff is per source, so an offline NAS cannot stall the other libraries.
struct ScanSchedule {
    private var results: [UUID: (count: Int, date: Date)] = [:]
    mutating func record(_ id: UUID, failed: Bool, now: Date = Date()) {
        if failed { results[id] = (min(4, (results[id]?.count ?? 0) + 1), now) }
        else { results[id] = (0, now) }
    }

    mutating func remove(_ id: UUID) {
        results.removeValue(forKey: id)
    }

    func lastChecked(_ id: UUID, lastScan: Date?) -> Date {
        max(lastScan ?? .distantPast, results[id]?.date ?? .distantPast)
    }

    func due(_ id: UUID, lastScan: Date?, minutes: Int, now: Date = Date()) -> Bool {
        guard minutes > 0 else { return false }
        let interval = Double(minutes * 60)
        if let failure = results[id], failure.count > 0 {
            let wait = min(4 * 3600, interval * Double(1 << failure.count))
            return now.timeIntervalSince(failure.date) >= wait
        }
        return now.timeIntervalSince(lastChecked(id, lastScan: lastScan)) >= interval
    }
}
