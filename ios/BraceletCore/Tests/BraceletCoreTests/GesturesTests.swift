import XCTest
@testable import BraceletCore

private func eventsData(version: UInt8 = 1, state: UInt8, pause: UInt16 = 0, off: UInt32 = 0,
                        markers: [BoardMarker] = []) -> Data {
    var d = Data([version, state])
    d.appendLE(pause)
    d.appendLE(off)
    d.append(UInt8(markers.count))
    for m in markers {
        d.appendLE(m.id)
        d.appendLE(m.session)
        d.appendLE(m.index)
    }
    return d
}

final class BoardEventsTests: XCTestCase {
    func testParsing() throws {
        let markers = [BoardMarker(id: 7, session: 1_800_000_000, index: 500),
                       BoardMarker(id: 70_000, session: 1_800_000_000, index: 90_000)]
        let e = try XCTUnwrap(BoardEvents(eventsData(state: 3, pause: 1800, off: 123_456, markers: markers)))
        XCTAssertEqual(e.state, .paused)
        XCTAssertEqual(e.pauseRemaining, 1800)
        XCTAssertEqual(e.micOffFrames, 123_456)
        XCTAssertEqual(e.markers, markers)
        XCTAssertEqual(BoardEvents(eventsData(state: 1))?.markers, [])
    }

    func testRejectsUnknownOrMalformed() {
        XCTAssertNil(BoardEvents(eventsData(version: 2, state: 1)))
        XCTAssertNil(BoardEvents(eventsData(state: 4)))
        XCTAssertNil(BoardEvents(eventsData(state: 1).dropLast()))
        XCTAssertNil(BoardEvents(eventsData(state: 1) + Data([0])))
        let many = (0..<9).map { BoardMarker(id: UInt32($0), session: 1, index: UInt32($0)) }
        XCTAssertNil(BoardEvents(eventsData(state: 1, markers: many)))
    }

    func testMarkerAcknowledgementAndBody() throws {
        XCTAssertEqual([UInt8](BraceletProtocol.command(.acknowledgeMarker, session: 0x01020304)),
                       [9, 4, 3, 2, 1, 0, 0, 0, 0])
        let marker = BoardMarker(id: 1, session: 1_800_000_000, index: 1000)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: marker.body) as? [String: Any])
        XCTAssertEqual(body["marker_id"] as? String, "1800000000-1000")
        XCTAssertEqual(body["time_ms"] as? Int, 1_800_000_019_840)
    }

    func testMicHold() {
        let now = Date(timeIntervalSince1970: 1000), end = now.addingTimeInterval(60)
        XCTAssertEqual(MicHold.current(state: .still, pauseEnd: nil, connected: true, now: now), .still)
        XCTAssertEqual(MicHold.current(state: .paused, pauseEnd: end, connected: true, now: now), .paused(until: end))
        XCTAssertNil(MicHold.current(state: .listening, pauseEnd: nil, connected: true, now: now))
        XCTAssertNil(MicHold.current(state: nil, pauseEnd: nil, connected: true, now: now))
        XCTAssertEqual(MicHold.current(state: nil, pauseEnd: end, connected: false, now: now), .paused(until: end))
        XCTAssertNil(MicHold.current(state: nil, pauseEnd: end, connected: false, now: end))
    }
}

final class MarkerStoreTests: TempDirTestCase {
    let a = BoardMarker(id: 1, session: 1_800_000_000, index: 10)
    let b = BoardMarker(id: 2, session: 1_800_000_000, index: 20)
    func store() throws -> MarkerStore { try MarkerStore(directory: dir.appendingPathComponent("m")) }

    func testPersistedAndDeduplicatedBySessionAndIndex() throws {
        XCTAssertTrue(try store().save(b))
        XCTAssertTrue(try store().save(a))
        XCTAssertFalse(try store().save(BoardMarker(id: 99, session: a.session, index: a.index)))
        XCTAssertEqual(try store().pending(), [a, b])
        try store().markSent(a)
        XCTAssertFalse(try store().save(a))
        XCTAssertEqual(try store().pending(), [b])
    }

    func testDiscardedIsNeverSent() throws {
        try store().save(a, discard: true)
        XCTAssertEqual(try store().pending(), [])
    }

    func testWriteFailureThrows() throws {
        let s = try store()
        try FileManager.default.removeItem(at: s.directory)
        XCTAssertThrowsError(try s.save(a))
    }

    func testKeptUntil200Ok() async throws {
        let s = try store()
        try s.save(a)
        try s.save(b)
        var calls = 0
        await s.deliver { _ in calls += 1; return nil }
        XCTAssertEqual(calls, 1)
        await s.deliver { _ in (500, Data()) }
        await s.deliver { _ in (200, Data("<html>".utf8)) }
        XCTAssertEqual(s.pending(), [a, b])
        await s.deliver { body in
            body == self.a.body ? (400, Data()) : (200, Data(#"{"ok":true}"#.utf8))
        }
        XCTAssertEqual(s.pending(), [a])
    }
}

final class ListeningLedgerTests: XCTestCase {
    let s: UInt32 = 1_800_000_000
    var key: String { String(s) }

    func testWithoutEventsPositionIsListeningTime() {
        var l = ListeningLedger()
        l.note(session: s, position: 100, events: false, at: 0)
        XCTAssertNil(l.listened(at: 1)[key])
        XCTAssertEqual(l.listened(at: 5)[key], 100)
    }

    func testContinuousStreamStillSettles() {
        var l = ListeningLedger()
        for i in 0...200 { l.note(session: s, position: i, events: false, at: Double(i) / 10) }
        XCTAssertGreaterThan(l.listened(at: 20)[key] ?? 0, 130)
    }

    func testMicOffTimeIsRemovedEvenWhenAnnouncedAfterTheJump() {
        var l = ListeningLedger()
        XCTAssertTrue(l.setBoardSession(s))
        l.noteMicOff(0)
        l.note(session: s, position: 1000, events: true, at: 0)
        // Resume: the position jumps, EVENTS follows.
        l.note(session: s, position: 91_000, events: true, at: 100)
        XCTAssertEqual(l.noteMicOff(90_000), 90_000)
        XCTAssertEqual(l.listened(at: 106)[key], 1000)
        XCTAssertEqual(l.noteMicOff(90_000), 0)
    }

    func testNothingCountedUntilBoardSessionAndMicOffKnown() {
        var l = ListeningLedger()
        l.noteMicOff(500)  // unknown session: ignored
        l.note(session: s, position: 1000, events: true, at: 0)
        XCTAssertTrue(l.setBoardSession(s))
        XCTAssertFalse(l.setBoardSession(s))
        l.note(session: s, position: 1000, events: true, at: 0)
        XCTAssertNil(l.listened(at: 10)[key])
        l.noteMicOff(500)
        l.note(session: s, position: 1000, events: true, at: 10)
        l.note(session: s - 1, position: 7000, events: true, at: 10)
        XCTAssertEqual(l.listened(at: 20), [key: 500])
    }

    func testConnectionLossDropsUnsettledPositions() {
        var l = ListeningLedger(positions: [key: 200])
        l.note(session: s, position: 90_000, events: false, at: 0)
        l.connectionLost()
        XCTAssertEqual(l.listened(at: 60)[key], 200)
        XCTAssertNil(l.boardSession)
    }
}

final class MicOffCaptureTests: TempDirTestCase {
    func testStillStatusKeepsRecordingFlagAndJumpIsNotSilence() throws {
        let capture = CaptureSession(directory: dir, segmentDuration: 300)
        let now = Date()
        try capture.ingest(XCTUnwrap(AudioPacket(message(seq: 0, index: 0, frames: 2))), now: now)
        XCTAssertNotNil(try capture.flushForAcknowledgement())
        try capture.close()
        XCTAssertNil(capture.activeSegmentURL)
        // After the pause: sequence continues, position advanced by the off time.
        capture.noteMicOff(90_000)
        try capture.ingest(XCTUnwrap(AudioPacket(message(seq: 2, index: 90_012, frames: 1))), now: now)
        XCTAssertEqual(capture.stats.skippedSilenceFrames, 10)
        XCTAssertEqual(capture.stats.missingFrames, 0)
        XCTAssertEqual(try capture.flushForAcknowledgement(), Acknowledgement(session: 1_800_000_000, sequence: 2))
    }
}
