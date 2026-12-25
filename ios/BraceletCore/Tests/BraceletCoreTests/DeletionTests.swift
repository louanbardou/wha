import XCTest
@testable import BraceletCore

final class DeletionTests: XCTestCase {
    private func json(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

    func testBodies() throws {
        XCTAssertEqual(json(try DeletionTarget.conversations([12, 15]).body()), #"{"conversation_ids":[12,15]}"#)
        // The server's raw integer goes back as is, milliseconds included.
        XCTAssertEqual(json(try DeletionTarget.block(date: "2026-11-28", startMs: 1_795_881_600_123).body()),
                       #"{"block_start_ms":1795881600123,"date":"2026-11-28"}"#)
    }

    func testParisDay() {
        let iso = ISO8601DateFormatter()
        XCTAssertEqual(ParisDay.string(from: iso.date(from: "2026-11-28T22:59:59Z")!), "2026-11-28")
        XCTAssertEqual(ParisDay.string(from: iso.date(from: "2026-11-28T23:00:00Z")!), "2026-11-29")
        XCTAssertEqual(ParisDay.string(from: iso.date(from: "2026-07-01T22:30:00Z")!), "2026-07-02")
    }

    func testReply() throws {
        XCTAssertEqual(try DeletionTarget.deletedCount(status: 200, data: Data(#"{"deleted":3}"#.utf8)), 3)
        // Already deleted: the content is no longer taken into account.
        XCTAssertEqual(try DeletionTarget.deletedCount(status: 200, data: Data(#"{"deleted":0}"#.utf8)), 0)
        for (status, body, failure) in [(202, #"{"deleted":1}"#, DeletionFailure.status(202)),
                                        (401, "", .status(401)), (500, "", .status(500)),
                                        (200, "<html>", .badReply), (200, #"{"ok":true}"#, .badReply)] {
            XCTAssertThrowsError(try DeletionTarget.deletedCount(status: status, data: Data(body.utf8))) {
                XCTAssertEqual($0 as? DeletionFailure, failure)
            }
        }
        XCTAssertEqual(DeletionFailure.network.localizedDescription, "Deletion not confirmed (network).")
        XCTAssertEqual(DeletionFailure.status(500).localizedDescription, "Failed: server replied with code 500.")
    }

    func testKeysAreStableAndDistinct() {
        XCTAssertEqual(DeletionTarget.conversations([7]).key, "c7")
        XCTAssertEqual(DeletionTarget.block(date: "2026-11-28", startMs: 7).key, "b7")
    }

    func testRemoval() {
        let blocks = [(startMs: 100, conversationIDs: [1, 2]), (startMs: 200, conversationIDs: [3])]
        var removal = Removal(.block(date: "2026-11-28", startMs: 100), blocks: blocks)
        XCTAssertTrue(removal.hides(blockStartMs: 100))
        XCTAssertFalse(removal.hides(blockStartMs: 200))
        XCTAssertEqual(removal.conversationIDs, [1, 2])

        let one = Removal(.conversations([3]), blocks: blocks)
        XCTAssertTrue(one.blockStarts.isEmpty)
        XCTAssertFalse(one.hides(conversationID: nil))
        removal.formUnion(one)
        XCTAssertEqual(removal.conversationIDs, [1, 2, 3])
    }

    func testRefreshCannotResurrectNorAnticipate() {
        var tracker = DeletionTracker()
        let before = tracker.ticket()
        XCTAssertTrue(tracker.accepts(before))

        XCTAssertTrue(tracker.begin("c1"))
        XCTAssertFalse(tracker.begin("c1"), "no double send")
        XCTAssertTrue(tracker.isPending("c1"))
        let during = tracker.ticket()
        XCTAssertFalse(tracker.accepts(before))
        XCTAssertFalse(tracker.accepts(during))

        tracker.finish("c1")
        XCTAssertFalse(tracker.isPending("c1"))
        XCTAssertFalse(tracker.accepts(before), "reply sent before the deletion, arrived after")
        XCTAssertFalse(tracker.accepts(during))
        XCTAssertTrue(tracker.accepts(tracker.ticket()))
    }

    func testTwoDeletionsAtOnce() {
        var tracker = DeletionTracker()
        XCTAssertTrue(tracker.begin("c1"))
        XCTAssertTrue(tracker.begin("b2"))
        tracker.finish("c1")
        XCTAssertFalse(tracker.accepts(tracker.ticket()))
        tracker.finish("b2")
        XCTAssertTrue(tracker.accepts(tracker.ticket()))
        let ticket = tracker.ticket()
        tracker.finish("b2")
        XCTAssertTrue(tracker.accepts(ticket))
    }

    func testSwipeBeginsOnlyHorizontallyAndLeftward() {
        XCTAssertTrue(SwipeReveal.shouldBegin(velocityX: -300, velocityY: 40))
        XCTAssertFalse(SwipeReveal.shouldBegin(velocityX: -100, velocityY: 300), "scrolling")
        XCTAssertFalse(SwipeReveal.shouldBegin(velocityX: -300, velocityY: 250), "diagonal")
        XCTAssertFalse(SwipeReveal.shouldBegin(velocityX: 300, velocityY: 0), "back swipe")
        XCTAssertFalse(SwipeReveal.shouldBegin(velocityX: 0, velocityY: 0))
    }

    func testSwipeDeletesOnlyFarEnoughOrFlicked() {
        XCTAssertEqual(SwipeReveal.offset(translation: -50), -50)
        XCTAssertEqual(SwipeReveal.offset(translation: 50), 0)
        XCTAssertTrue(SwipeReveal.deletes(offset: -120, velocityX: 0))
        XCTAssertFalse(SwipeReveal.deletes(offset: -90, velocityX: 0), "too short")
        XCTAssertTrue(SwipeReveal.deletes(offset: -70, velocityX: -1200), "quick flick")
        XCTAssertFalse(SwipeReveal.deletes(offset: -30, velocityX: -1200), "barely moved")
        XCTAssertFalse(SwipeReveal.deletes(offset: -150, velocityX: 600), "back before release")
        XCTAssertFalse(SwipeReveal.deletes(offset: 0, velocityX: -2000))
    }
}
