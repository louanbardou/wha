import XCTest
@testable import BraceletCore

final class DailyTasksTests: XCTestCase {
    private let paris = TimeZone(identifier: "Europe/Paris")!

    private func decode(_ json: String) throws -> DailyList { try JSONDecoder().decode(DailyList.self, from: Data(json.utf8)) }

    func testContractExample() throws {
        let list = try decode(#"""
        {"generated_at": 1796637600000, "updating": false, "lang": "en",
         "tasks": [{"id": "stable", "kind": "prepare", "text": "Prepare", "quote": null, "time_ms": 1796630000000}],
         "questions": ["a", "b", "c"]}
        """#)
        XCTAssertTrue(list.isGenerated)
        XCTAssertEqual(list.tasks.first?.kind, .prepare)
        XCTAssertNil(list.tasks.first?.quote)
        XCTAssertEqual(list.tasks.first?.time, Date(timeIntervalSince1970: 1_796_630_000))
        XCTAssertEqual(list.questions(or: ["x"]), ["a", "b", "c"])
        // The copy kept on the iPhone reads back identically.
        XCTAssertEqual(try JSONDecoder().decode(DailyList.self, from: JSONEncoder().encode(list)), list)
    }

    func testNeverGeneratedAndOtherAnswers() throws {
        let never = try decode(#"{"generated_at": null, "updating": true, "tasks": [], "questions": []}"#)
        XCTAssertFalse(never.isGenerated)
        XCTAssertTrue(never.updating)
        XCTAssertEqual(never.questions(or: ["x", "y", "z"]), ["x", "y", "z"])
        XCTAssertThrowsError(try decode(#"{"error": "not found"}"#))
    }

    func testBadEntriesAreIgnored() throws {
        let list = try decode(#"{"generated_at": 1, "tasks": [{"text": "no id"}, {"id": "a", "text": "  ", "kind": "x"}, {"id": "b", "text": "Do it", "kind": "new"}], "questions": ["a", " ", "b"]}"#)
        XCTAssertEqual(Todo.list(list, hidden: []).map(\.serverID), ["b"])
        XCTAssertEqual(Todo.list(list, hidden: []).first?.kind, .action)
        XCTAssertEqual(list.questions(or: ["fixed"]), ["a", "b"])
    }

    func testFiveAtMostAndHiddenOnesStayAway() {
        let list = DailyList(generatedAt: 1, tasks: (1...8).map { DailyTask(id: "\($0)", text: "Task \($0)") })
        XCTAssertEqual(Todo.list(list, hidden: []).count, 5)
        XCTAssertEqual(Todo.list(list, hidden: ["today|1"]).first?.serverID, "2")
    }

    func testTag() {
        let now = ISO8601DateFormatter().date(from: "2026-12-07T20:00:00Z")!
        func tag(_ kind: TaskKind, _ iso: String) -> String {
            Todo(DailyTask(id: "a", kind: kind, text: "t",
                           timeMs: ISO8601DateFormatter().date(from: iso)!.timeIntervalSince1970 * 1000)).tag(now: now, zone: paris)
        }
        XCTAssertEqual(tag(.action, "2026-12-07T09:05:00Z"), "ACTION · 10:05")
        XCTAssertEqual(tag(.prepare, "2026-12-06T15:40:00Z"), "PREPARE · yesterday 16:40")
        XCTAssertEqual(tag(.action, "2026-12-04T15:40:00Z"), "ACTION · Fri 16:40")
        XCTAssertEqual(tag(.action, "2026-11-20T15:40:00Z"), "ACTION · 20 Nov")
        XCTAssertEqual(Todo(day: "2026-12-07", text: "t").tag(now: now), "TO DO")
    }

    func testFeedbackWaitsThenLeavesInOrder() async {
        let defaults = UserDefaults(suiteName: "feedbackTests")!
        defaults.removePersistentDomain(forName: "feedbackTests")
        let queue = TaskFeedbackQueue(defaults: defaults)
        queue.add(TaskFeedback(id: "a", action: .dismissed, text: "one"))
        queue.add(TaskFeedback(id: "b", action: .sent, text: "two"))
        await queue.flush { _ in nil }
        XCTAssertEqual(queue.pending.map(\.id), ["a", "b"], "offline: everything stays")
        for status in [401, 404, 429, 500] {
            await queue.flush { _ in status }
            XCTAssertEqual(queue.pending.count, 2)
        }
        var bodies: [[String: String]] = []
        await queue.flush { body in
            bodies.append(try! JSONSerialization.jsonObject(with: body) as! [String: String])
            return bodies.count == 1 ? 400 : 200
        }
        XCTAssertEqual(bodies, [["id": "a", "action": "dismissed", "text": "one"], ["id": "b", "action": "sent", "text": "two"]])
        XCTAssertTrue(queue.pending.isEmpty, "a permanent refusal does not block the rest")
    }

    func testProfileLimit() {
        XCTAssertEqual(TaskProfile.clipped(String(repeating: "é", count: 700)).unicodeScalars.count, 600)
        XCTAssertEqual(TaskProfile.clipped("short"), "short")
    }

    func testPauseEndedByTaps() {
        let t = Date(timeIntervalSince1970: 1_000_000)
        func after(_ s: TimeInterval) -> Date { t.addingTimeInterval(s) }
        var watch = PauseWatch()
        XCTAssertEqual(watch.note(state: .listening, remaining: 0, now: t), .nothing)
        XCTAssertEqual(watch.note(state: .paused, remaining: 1800, now: t), .nothing)
        XCTAssertEqual(watch.note(state: .listening, remaining: 0, now: after(60)), .resumedByTaps)
        XCTAssertEqual(watch.note(state: .listening, remaining: 0, now: after(61)), .nothing, "only once")
    }

    func testPauseEndedOtherwiseIsSilent() {
        let t = Date(timeIntervalSince1970: 1_000_000)
        func after(_ s: TimeInterval) -> Date { t.addingTimeInterval(s) }
        // Expiry.
        var watch = PauseWatch()
        _ = watch.note(state: .paused, remaining: 1800, now: t)
        XCTAssertEqual(watch.note(state: .listening, remaining: 0, now: after(1799)), .ended)
        // "Resume" in the app, with a reading still paused before the reply.
        _ = watch.note(state: .paused, remaining: 1800, now: t)
        watch.appAsked(seconds: 0)
        _ = watch.note(state: .paused, remaining: 1790, now: after(10))
        XCTAssertEqual(watch.note(state: .listening, remaining: 0, now: after(11)), .ended)
        // Pause requested by the app, with a reading still listening.
        watch.appAsked(seconds: 1800)
        XCTAssertEqual(watch.note(state: .listening, remaining: 0, now: t), .nothing)
        _ = watch.note(state: .paused, remaining: 1800, now: t)
        XCTAssertEqual(watch.note(state: .listening, remaining: 0, now: after(60)), .ended)
        // Reboot: the band forgets the pause, then the app sends START.
        _ = watch.note(state: .paused, remaining: 1800, now: t)
        XCTAssertEqual(watch.note(state: .off, remaining: 0, now: after(60)), .ended)
        XCTAssertEqual(watch.note(state: .listening, remaining: 0, now: after(61)), .nothing)
        // "Resume" with no known pause: the next one is still the taps'.
        watch.appAsked(seconds: 0)
        _ = watch.note(state: .paused, remaining: 1800, now: t)
        XCTAssertEqual(watch.note(state: .listening, remaining: 0, now: after(60)), .resumedByTaps)
        // Plugged in during the pause: it keeps running.
        _ = watch.note(state: .paused, remaining: 1800, now: t)
        XCTAssertEqual(watch.note(state: .off, remaining: 1700, now: after(100)), .nothing)
        XCTAssertEqual(watch.note(state: .paused, remaining: 1600, now: after(200)), .nothing)
        XCTAssertEqual(watch.note(state: .listening, remaining: 0, now: after(300)), .resumedByTaps)
        XCTAssertEqual(WhaNotice.resumed.title, "Listening again")
    }
}

final class SeenMemoryTests: XCTestCase {
    func testShownInASessionIsGoneInTheNextAndUsedIsGoneAtOnce() {
        let defaults = UserDefaults(suiteName: "seenMemoryTests")!
        defaults.removePersistentDomain(forName: "seenMemoryTests")
        let memory = SeenMemory(defaults: defaults, key: "k")
        memory.show(["What did I promise?", "Where did I change my mind?"], "one")
        XCTAssertTrue(memory.isFresh("What did I promise?", "one"))
        XCTAssertFalse(memory.isFresh("what did i promise? ", "two"))
        XCTAssertTrue(memory.isFresh("Something new", "two"))
        memory.use("Where did I change my mind?")
        XCTAssertFalse(memory.isFresh("Where did I change my mind?", "one"))
    }

    func testTimeAtTheEndOfALine() {
        XCTAssertEqual(splitWhen("Send the photos (13:14)").when, "13:14")
        XCTAssertEqual(splitWhen("Send the photos (13:14)").text, "Send the photos")
        XCTAssertEqual(splitWhen("Colour code (3–6 Dec).").when, "3–6 Dec")
        XCTAssertNil(splitWhen("The small box (not the big one)").when)
        XCTAssertNil(splitWhen("(2)").when)
    }
}
