import XCTest
@testable import Lumina

final class PlaybackSyncTests: XCTestCase {
    func testTakeoverAndDelayedExit() {
        let claims = PlaybackClaims()
        let id = UUID()
        let a = claims.begin(id, isPrivate: false)
        let p = claims.begin(id, isPrivate: true)
        XCTAssertTrue(claims.accepts(id, isPrivate: false, ticket: a, sequence: 2))
        XCTAssertFalse(claims.accepts(id, isPrivate: false, ticket: a, sequence: 1))
        XCTAssertEqual(claims.decision(id, isPrivate: false, ticket: a, sequence: 2), .duplicate)
        XCTAssertEqual(claims.decision(id, isPrivate: false, ticket: nil, sequence: nil), .superseded)
        XCTAssertNil(claims.resumeOrBegin(id, isPrivate: false, request: "old", retry: true))
        let b = claims.begin(id, isPrivate: false)
        XCTAssertFalse(claims.accepts(id, isPrivate: false, ticket: a, sequence: 3))
        claims.clear(isPrivate: true)
        XCTAssertFalse(claims.accepts(id, isPrivate: true, ticket: p))
        XCTAssertTrue(claims.accepts(id, isPrivate: false, ticket: b))
        claims.invalidate(id, isPrivate: false)
        XCTAssertFalse(claims.accepts(id, isPrivate: false, ticket: b))
    }

    func testRetryDoesNotStealNewerSession() {
        let claims = PlaybackClaims()
        let id = UUID()
        let ticket = claims.resumeOrBegin(id, isPrivate: false, request: "a", retry: false)
        XCTAssertEqual(ticket, claims.resumeOrBegin(id, isPrivate: false, request: "a", retry: true))
        let next = claims.resumeOrBegin(id, isPrivate: false, request: "b", retry: false)
        XCTAssertNil(claims.resumeOrBegin(id, isPrivate: false, request: "a", retry: true))
        XCTAssertNotEqual(ticket, next)
        XCTAssertTrue(claims.resetHistory(isPrivate: false) { true })
        XCTAssertEqual(claims.decision(id, isPrivate: false, ticket: next, sequence: 1), .superseded)
        claims.clear(isPrivate: false)
        XCTAssertEqual(claims.decision(id, isPrivate: false, ticket: next, sequence: 1), .expired)
    }

    func testActivePlayerSurvivesEviction() {
        let claims = PlaybackClaims()
        let id = UUID()
        let ticket = claims.begin(id, isPrivate: false)
        for _ in 1..<1024 { _ = claims.begin(UUID(), isPrivate: false) }
        XCTAssertTrue(claims.accepts(id, isPrivate: false, ticket: ticket))
        _ = claims.begin(UUID(), isPrivate: false)
        XCTAssertTrue(claims.accepts(id, isPrivate: false, ticket: ticket))
    }

    func testLocalResumeAfterCastingUsesNewWriter() {
        let claims = PlaybackClaims()
        let item = UUID()
        let original = claims.begin(item, isPrivate: false)
        let renderer = claims.begin(item, isPrivate: false)
        XCTAssertFalse(claims.accepts(item, isPrivate: false, ticket: original))
        XCTAssertTrue(claims.accepts(item, isPrivate: false, ticket: renderer))
        let resumed = claims.reclaimAfterCast(item).ticket
        XCTAssertTrue(claims.accepts(item, isPrivate: false, ticket: resumed))
        XCTAssertFalse(claims.accepts(item, isPrivate: false, ticket: renderer))
        XCTAssertFalse(claims.accepts(item, isPrivate: false, ticket: original))
    }

    func testAutoAdvanceFailureDoesNotResetLaterCommands() {
        XCTAssertTrue(CastContinuation.ownsFailedAdvance(start: 8, current: 8))
        XCTAssertTrue(CastContinuation.ownsFailedAdvance(start: 8, current: 9))
        XCTAssertFalse(CastContinuation.ownsFailedAdvance(start: 8, current: 10))
        XCTAssertTrue(CastContinuation.ownsFailedAdvance(start: .max, current: 0))
    }

    func testCastHandoffUsesOnlyConfirmedPositionForCurrentOwner() {
        let claims = PlaybackClaims()
        let id = UUID()
        let renderer = claims.begin(id, isPrivate: false)
        claims.confirmCast(id, ticket: renderer, position: 4)
        XCTAssertEqual(claims.reclaimAfterCast(id).resume, 4)
        let newRenderer = claims.begin(id, isPrivate: false)
        claims.confirmCast(id, ticket: renderer, position: 1200)
        claims.confirmCast(id, ticket: newRenderer, position: .nan)
        XCTAssertEqual(claims.reclaimAfterCast(id).resume, 0)
        let next = claims.begin(id, isPrivate: false)
        claims.confirmCast(id, ticket: next, position: 76)
        claims.invalidate(id, isPrivate: false)
        XCTAssertEqual(claims.reclaimAfterCast(id).resume, 0)
    }

    func testRemoteSourceInputsMatchAcrossClients() throws {
        func source(_ kind: SourceKind, _ path: String, port: Int? = nil, replacing old: MediaSource? = nil) throws -> MediaSource {
            try MediaSource.remote(replacing: old, kind: kind, name: "", contentType: .movies,
                                   host: " nas.invalid ", port: port, shareOrExport: path, subpath: "/Films/",
                                   username: " viewer ", useTLS: false, allowInsecureTLS: false)
        }
        let smb = try source(.smb, #"\Movies\Series"#)
        XCTAssertEqual(smb.smbHost, "nas.invalid")
        XCTAssertEqual(smb.smbShare, "Movies")
        XCTAssertEqual(smb.smbSubpath, "Series/Films")
        XCTAssertEqual(smb.smbUsername, "viewer")
        let edited = try source(.smb, "Other", replacing: smb)
        XCTAssertEqual(edited.id, smb.id)
        XCTAssertEqual(edited.createdAt, smb.createdAt)
        XCTAssertEqual(edited.name, smb.name)
        let nfs = try source(.nfs, "volume1/videos/")
        XCTAssertEqual(nfs.smbShare, "/volume1/videos")
        XCTAssertNil(nfs.smbUsername)
        XCTAssertEqual(try source(.nfs, "/").smbShare, "/")
        XCTAssertEqual(try source(.webdav, "").smbPort, 5005)
        XCTAssertTrue(try source(.ftps, "").useTLS)
        XCTAssertThrowsError(try source(.smb, ""))
        XCTAssertThrowsError(try source(.ftp, "", port: 65536))
    }

    func testCredentialReuseBoundToDestination() {
        let old = MediaSource(name: "Test", kind: .webdav, smbHost: "old.invalid", smbPort: 5006,
                              smbUsername: "viewer", keychainAccount: "fixture", useTLS: true, allowInsecureTLS: false)
        var changed = old
        changed.smbSubpath = "Archive"
        XCTAssertNoThrow(try changed.validatePassword("", replacing: old))
        for edit in [\MediaSource.smbHost, \MediaSource.smbUsername] {
            changed = old
            changed[keyPath: edit] = "other"
            XCTAssertThrowsError(try changed.validatePassword("", replacing: old))
            XCTAssertNoThrow(try changed.validatePassword("fresh", replacing: old))
        }
        changed = old
        changed.smbPort = 443
        XCTAssertThrowsError(try changed.validatePassword("", replacing: old))
        changed = old
        changed.allowInsecureTLS = true
        XCTAssertThrowsError(try changed.validatePassword("", replacing: old))
        changed = old
        changed.useTLS = false
        XCTAssertThrowsError(try changed.validatePassword("", replacing: old))
    }

    func testFailedHistoryEditKeepsPlaybackOwnership() {
        let claims = PlaybackClaims()
        for priv in [false, true] {
            let item = UUID()
            let player = claims.begin(item, isPrivate: priv)
            XCTAssertFalse(claims.commitEdit(item, isPrivate: priv) { false })
            XCTAssertTrue(claims.accepts(item, isPrivate: priv, ticket: player))
            XCTAssertTrue(claims.commitEdit(item, isPrivate: priv) { true })
            XCTAssertFalse(claims.accepts(item, isPrivate: priv, ticket: player))
        }
    }

    func testHistoryClearOnlyRevokesWritersInCommittedSpace() {
        let claims = PlaybackClaims()
        let id = UUID()
        let main = claims.begin(id, isPrivate: false)
        let priv = claims.begin(id, isPrivate: true)
        XCTAssertFalse(claims.resetHistory(isPrivate: true) { false })
        XCTAssertTrue(claims.accepts(id, isPrivate: true, ticket: priv))
        XCTAssertTrue(claims.resetHistory(isPrivate: false) { true })
        XCTAssertFalse(claims.accepts(id, isPrivate: false, ticket: main))
        XCTAssertTrue(claims.accepts(id, isPrivate: true, ticket: priv))
    }

    func testAutomaticScanBackoff() {
        var schedule = ScanSchedule()
        let a = UUID(), b = UUID(), now = Date()
        XCTAssertFalse(schedule.due(a, lastScan: nil, minutes: 0))
        schedule.record(a, failed: true, now: now)
        XCTAssertFalse(schedule.due(a, lastScan: nil, minutes: 5, now: now.addingTimeInterval(301)))
        XCTAssertTrue(schedule.due(b, lastScan: now, minutes: 5, now: now.addingTimeInterval(301)))
        XCTAssertTrue(schedule.due(a, lastScan: nil, minutes: 5, now: now.addingTimeInterval(601)))
        schedule.record(a, failed: false, now: now)
        XCTAssertFalse(schedule.due(a, lastScan: nil, minutes: 5, now: now))
        XCTAssertFalse(schedule.due(a, lastScan: now, minutes: 5, now: now))
    }
}
