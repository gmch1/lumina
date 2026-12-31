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
        claims.resetHistory(isPrivate: false)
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
