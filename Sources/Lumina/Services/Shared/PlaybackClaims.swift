import Foundation

/// Access only on DatabaseManager.progressWrites, alongside the SQLite write.
/// A new player supersedes the old one even if it starts at an earlier position.
final class PlaybackClaims: @unchecked Sendable {
    static let shared = PlaybackClaims()
    private struct Key: Hashable {
        let item: UUID
        let isPrivate: Bool
    }
    private struct Owner {
        let ticket: UUID
        var touched = Date()
        let request: String?
        var sequence = 0
        var castPosition: Double?
    }
    private let activityLock = NSLock()
    private var lastActivity = Date.distantPast
    func notePlayback() {
        activityLock.lock()
        lastActivity = Date()
        activityLock.unlock()
    }
    var recentlyPlaying: Bool {
        activityLock.lock()
        defer { activityLock.unlock() }
        return Date().timeIntervalSince(lastActivity) < 35
    }

    private var owners: [Key: Owner] = [:]
    private var lastWriteTimestamp = Date.distantPast

    func nextTimestamp() -> Date {
        let now = Date()
        let next = now > lastWriteTimestamp ? now : lastWriteTimestamp.addingTimeInterval(0.001)
        lastWriteTimestamp = next
        return next
    }

    func resumeOrBegin(_ item: UUID, isPrivate: Bool, request: String?, retry: Bool) -> UUID? {
        if let existing = owners[Key(item: item, isPrivate: isPrivate)] {
            if let request, existing.request == request { return existing.ticket }
            if retry { return nil }
        }
        return begin(item, isPrivate: isPrivate, request: request)
    }

    func begin(_ item: UUID, isPrivate: Bool, request: String? = nil) -> UUID {
        if owners.count >= 1024, owners[Key(item: item, isPrivate: isPrivate)] == nil,
           let oldest = owners.min(by: { $0.value.touched < $1.value.touched }) {
            owners.removeValue(forKey: oldest.key)
        }
        notePlayback()
        let ticket = UUID()
        owners[Key(item: item, isPrivate: isPrivate)] = Owner(ticket: ticket, request: request)
        return ticket
    }

    // Preserve even short, unflushed casts until ownership changes. A delayed
    // report from a previous renderer cannot overwrite a newer session.
    func confirmCast(_ item: UUID, ticket: UUID, position: Double) {
        let key = Key(item: item, isPrivate: false)
        guard owners[key]?.ticket == ticket, position.isFinite, position >= 0 else { return }
        owners[key]?.castPosition = position
    }

    func reclaimAfterCast(_ item: UUID) -> (ticket: UUID, resume: Double) {
        let position = owners[Key(item: item, isPrivate: false)]?.castPosition ?? 0
        return (begin(item, isPrivate: false), position)
    }

    enum Decision { case write, duplicate, superseded, expired }

    func decision(_ item: UUID, isPrivate: Bool, ticket: UUID?, sequence: Int?) -> Decision {
        let key = Key(item: item, isPrivate: isPrivate)
        guard let owner = owners[key] else { return ticket == nil ? .write : .expired }
        guard owner.ticket == ticket else { return .superseded }
        if let sequence, sequence <= owner.sequence { return .duplicate }
        return .write
    }

    func accepts(_ item: UUID, isPrivate: Bool, ticket: UUID, sequence: Int? = nil) -> Bool {
        guard decision(item, isPrivate: isPrivate, ticket: ticket, sequence: sequence) == .write else { return false }
        let key = Key(item: item, isPrivate: isPrivate)
        notePlayback()
        owners[key]?.touched = Date()
        if let sequence { owners[key]?.sequence = sequence }
        return true
    }

    /// Execute on the progress queue. A stale fingerprint or failed write must
    /// leave the current player's ownership intact.
    func commitEdit(_ item: UUID, isPrivate: Bool, write: () -> Bool) -> Bool {
        guard write() else { return false }
        invalidate(item, isPrivate: isPrivate)
        return true
    }

    func invalidate(_ item: UUID, isPrivate: Bool) {
        let key = Key(item: item, isPrivate: isPrivate)
        if owners[key] != nil { owners[key] = Owner(ticket: UUID(), request: nil) }
    }

    func resetHistory(isPrivate: Bool, write: () -> Bool) -> Bool {
        guard write() else { return false }
        for key in Array(owners.keys) where key.isPrivate == isPrivate {
            invalidate(key.item, isPrivate: isPrivate)
        }
        return true
    }

    func clear(isPrivate: Bool) {
        owners = owners.filter { $0.key.isPrivate != isPrivate }
    }
}
