import XCTest
@testable import BraceletCore

final class CaptureOwnersTests: XCTestCase {
    private let a = "a@example.com", b = "b@example.com"

    func testWithoutAnyAccountNothingIsHeld() {
        XCTAssertTrue(CaptureOwners().allows(from: 5, to: 6, account: ""))
        XCTAssertTrue(CaptureOwners().allows(from: nil, to: nil, account: a))
    }

    func testTheFirstAccountKeepsWhatCameBefore() {
        var owners = CaptureOwners()
        XCTAssertFalse(owners.signedIn(a, at: 1000))
        XCTAssertTrue(owners.allows(from: 5, to: 6, account: a))
        XCTAssertFalse(owners.signedIn(a, at: 2000))
        XCTAssertTrue(owners.allows(from: nil, to: nil, account: a))
    }

    func testAudioOfOneAccountNeverGoesToAnother() {
        var owners = CaptureOwners()
        owners.signedIn(a, at: 0)
        XCTAssertTrue(owners.signedIn(b, at: 10_000))
        // Captured under A, or between A signing out and B arriving.
        XCTAssertFalse(owners.allows(from: 5000, to: 9000, account: b))
        XCTAssertTrue(owners.allows(from: 5000, to: 9000, account: a))
        XCTAssertTrue(owners.allows(from: 10_000, to: 12_000, account: b))
        XCTAssertFalse(owners.allows(from: 10_000, to: 12_000, account: a))
        // Straddling: nobody's. Undated: held back.
        XCTAssertFalse(owners.allows(from: 9000, to: 11_000, account: a))
        XCTAssertFalse(owners.allows(from: 9000, to: 11_000, account: b))
        XCTAssertFalse(owners.allows(from: nil, to: nil, account: b))
        // A comes back: finds their own, not B's.
        XCTAssertTrue(owners.signedIn(a, at: 20_000))
        XCTAssertTrue(owners.allows(from: 5000, to: 9000, account: a))
        XCTAssertFalse(owners.allows(from: 12_000, to: 13_000, account: a))
    }

    func testTheCompiledKeyOnlyTakesTheDevelopersAudio() {
        var owners = CaptureOwners()
        owners.signedIn(a, at: 0)
        XCTAssertFalse(owners.allows(from: 1, to: 2, account: ""))
        owners.setDeveloper(true, account: a)
        XCTAssertTrue(owners.allows(from: 1, to: 2, account: ""))
        owners.signedIn(b, at: 100)
        XCTAssertFalse(owners.allows(from: 200, to: 300, account: ""))
    }

    func testItSurvivesARestartWithoutKeepingAddresses() throws {
        var owners = CaptureOwners()
        owners.signedIn(a, at: 0)
        let data = try JSONEncoder().encode(owners)
        XCTAssertEqual(try JSONDecoder().decode(CaptureOwners.self, from: data), owners)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("example.com"))
    }

    func testQueuedMarkersOfAnotherAccountAreHeldThenDiscarded() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MarkerStore(directory: directory)
        try store.save(BoardMarker(id: 1, session: 1_800_000_000, index: 0))
        try store.save(BoardMarker(id: 2, session: 1_800_000_100, index: 0))
        var sent = 0
        await store.deliver(where: { $0.session == 1_800_000_100 }) { _ in sent += 1; return (200, Data(#"{"ok":true}"#.utf8)) }
        XCTAssertEqual(sent, 1)
        XCTAssertEqual(store.pending().map(\.id), [1])
        store.discardPending()
        XCTAssertEqual(store.pending(), [])
        XCTAssertFalse(try store.save(BoardMarker(id: 1, session: 1_800_000_000, index: 0)))
    }

    func testAPendingVoiceReadingIsDroppedButAnOwedDeletionStays() {
        let folder = VoiceFolder(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { folder.removeAll() }
        folder.agree()
        folder.begin(VoiceRequest(startMs: 1, endMs: 2, segments: ["a"], createdMs: 3))
        folder.discardReading()
        XCTAssertNil(folder.local.request)
        folder.requestDeletion()
        folder.begin(VoiceRequest(startMs: 1, endMs: 2, segments: ["a"], createdMs: 3))
        folder.discardReading()
        XCTAssertTrue(folder.local.deletionOwed)
        XCTAssertNil(folder.local.request)
    }
}
