import XCTest
@testable import BraceletCore

final class RecordingGroupsTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_796_000_000)
    private func at(_ minutes: Double) -> Date { base.addingTimeInterval(minutes * 60) }
    private func entry(_ id: Int, _ minute: Double, length: Double = 5, _ title: String? = nil) -> RecordingEntry {
        RecordingEntry(id: id, start: at(minute), end: at(minute + length), title: title ?? "Topic \(id)")
    }

    // MARK: - Filter

    func testRealFailureTitlesAreHidden() {
        for title in ["Unclear Input", "Unclear conversation", "Brief utterance", "Brief Exchange", "Insufficient Transcript",
                      "Insufficient Content", "Short Exclamation", "Brief Interruption", "Conversation snippet",
                      "No usable content"] {
            XCTAssertTrue(TranscriptionFailure.isFailed(title: title, summary: "Something."), title)
        }
    }

    func testRealFailureSummariesAreHidden() {
        for summary in ["The provided content is too short to summarise.", "The transcript contains only a single word.",
                        "The content is empty.", "Nothing to summarize here."] {
            XCTAssertTrue(TranscriptionFailure.isFailed(title: "Hello", summary: summary), summary)
        }
        XCTAssertTrue(TranscriptionFailure.isFailed(title: "  ", summary: ""))
    }

    func testUsefulShortThingsStay() {
        XCTAssertFalse(TranscriptionFailure.isFailed(title: "Goodbye", summary: "Thanks, see you tomorrow."))
        XCTAssertFalse(TranscriptionFailure.isFailed(title: "Lunch with Sam", summary: "Send the photos, lunch on Thursday"))
        XCTAssertFalse(TranscriptionFailure.isFailed(title: "Coffee", summary: ""))
    }

    // MARK: - Grouping

    func testEmptyAndSingle() {
        XCTAssertTrue(RecordingGroups.make([]).isEmpty)
        let one = RecordingGroups.make([entry(1, 0, length: 12, "Call with Mum")])
        XCTAssertEqual(one.count, 1)
        XCTAssertEqual(one[0].members, [1])
        XCTAssertEqual(one[0].title, "Call with Mum")
        XCTAssertEqual(one[0].end, at(12))
    }

    func testCloseConversationsMergeAtThirtyMinutes() {
        // 0-5, then 35 (30 min after the end: merge), then 66 (31 min after 35-40: new card).
        let groups = RecordingGroups.make([entry(1, 0), entry(2, 35), entry(3, 71)])
        XCTAssertEqual(groups.map(\.members), [[1, 2], [3]])
        XCTAssertEqual(groups[0].start, at(0))
        XCTAssertEqual(groups[0].end, at(40))
    }

    func testOneToFortyNeverMoreThanEightNothingLostChronological() {
        for count in 1...40 {
            // 40-minute gaps: no natural merge, so `count` cards before reduction.
            let entries = (0..<count).map { entry($0, Double($0) * 45) }
            let groups = RecordingGroups.make(entries.shuffled())
            XCTAssertLessThanOrEqual(groups.count, 8, "count \(count)")
            XCTAssertEqual(groups.flatMap(\.members).sorted(), Array(0..<count), "count \(count)")
            XCTAssertEqual(groups.flatMap(\.members), Array(0..<count), "order, count \(count)")
            XCTAssertEqual(groups.count, min(count, 8))
            for (a, b) in zip(groups, groups.dropFirst()) { XCTAssertLessThanOrEqual(a.start, b.start) }
        }
    }

    func testSmallestNeighboursJoinFirst() {
        // Four natural cards of 3, 1, 1 and 3 conversations; limit 3: the two of size 1 are joined.
        let entries = [entry(0, 0), entry(1, 10), entry(2, 20),
                       entry(3, 100), entry(4, 200), entry(5, 300), entry(6, 310), entry(7, 320)]
        let groups = RecordingGroups.make(entries, maxCards: 3)
        XCTAssertEqual(groups.map(\.members), [[0, 1, 2], [3, 4], [5, 6, 7]])
    }

    func testDuplicatesInTitles() {
        let groups = RecordingGroups.make([entry(1, 0, "Coffee"), entry(2, 10, "coffee"), entry(3, 20, "Alex"),
                                           entry(4, 30, "Launch"), entry(5, 40, "Budget")])
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0].title, "Coffee · Alex · Launch +1")
    }

    func testTitleFromSubjects() {
        XCTAssertEqual(RecordingGroups.title(themes: ["Coffee", "Alex", "company launch"]), "Coffee · Alex · company launch")
        XCTAssertEqual(RecordingGroups.title(themes: ["Coffee", "Unclear Input", "Alex", "Brief utterance"]), "Coffee · Alex")
        XCTAssertEqual(RecordingGroups.title(themes: ["a", "b", "c", "d", "e"]), "a · b · c +2")
        XCTAssertEqual(RecordingGroups.title(themes: ["Unclear Input"]), "")
    }

    // MARK: - Deleting a day

    func testDayDeletionBatches() {
        XCTAssertTrue(DeletionTarget.batches(ids: []).isEmpty)
        XCTAssertEqual(DeletionTarget.batches(ids: [5, 3, 5, 9]), [.conversations([3, 5, 9])])
        let big = DeletionTarget.batches(ids: Array(0..<1201))
        XCTAssertEqual(big.count, 3)
        var total = 0
        for case .conversations(let ids) in big { XCTAssertLessThanOrEqual(ids.count, 500); total += ids.count }
        XCTAssertEqual(total, 1201)
        // Each batch is a `conversation_ids` request the server already knows.
        XCTAssertEqual(String(decoding: try DeletionTarget.batches(ids: [2, 1])[0].body(), as: UTF8.self), #"{"conversation_ids":[1,2]}"#)
    }
}
