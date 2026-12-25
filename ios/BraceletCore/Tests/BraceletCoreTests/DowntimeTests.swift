import XCTest
@testable import BraceletCore

final class DowntimeTests: XCTestCase {
    private var cal: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }
    private let t0 = Date(timeIntervalSince1970: Double(1_800_000_000 - 1_800_000_000 % 86400)) // midnight UTC

    private func obs(_ f: (inout DowntimeObservation) -> Void) -> DowntimeCause? {
        var o = DowntimeObservation(); f(&o); return o.cause(now: t0)
    }

    func testCausePriority() {
        XCTAssertNil(obs { _ in })
        XCTAssertEqual(obs { $0.charging = true }, .charging)
        XCTAssertEqual(obs { $0.link = .away; $0.charging = true }, .disconnected)
        XCTAssertEqual(obs { $0.link = .bluetoothOff }, .bluetoothOff)
        XCTAssertEqual(obs { $0.pauseUntil = t0.addingTimeInterval(60); $0.link = .away }, .pausedByUser)
        XCTAssertNil(obs { $0.pauseUntil = t0.addingTimeInterval(-1) })
        XCTAssertEqual(obs { $0.userStopped = true; $0.charging = true }, .stoppedByUser)
        XCTAssertEqual(obs { $0.boardOff = true }, .boardOff)
        XCTAssertEqual(obs { $0.memoryFull = true }, .memoryFull)
        XCTAssertFalse(DowntimeCause.memoryFull.isDowntime)
    }

    func testIntervalsOpenAndCloseAndShortOnesAreDropped() {
        var log = DowntimeLog()
        log.observe(nil, at: t0)
        log.observe(.disconnected, at: t0.addingTimeInterval(100))
        log.observe(.disconnected, at: t0.addingTimeInterval(200))
        XCTAssertEqual(log.entries.count, 1)
        log.observe(nil, at: t0.addingTimeInterval(400))
        XCTAssertEqual(log.entries[0].end, t0.addingTimeInterval(400))
        log.observe(.charging, at: t0.addingTimeInterval(500))
        log.observe(nil, at: t0.addingTimeInterval(503))
        XCTAssertEqual(log.entries.count, 1)
    }

    func testRelaunchAfterLongSilenceIsAppClosed() {
        var log = DowntimeLog()
        log.observe(nil, at: t0.addingTimeInterval(1000))
        XCTAssertNil(log.launch(at: t0.addingTimeInterval(1060)))
        XCTAssertEqual(log.entries.count, 0)
        XCTAssertEqual(log.launch(at: t0.addingTimeInterval(1060 + 3600)), 3600)
        XCTAssertEqual(log.entries.last?.cause, .appClosed)
        XCTAssertEqual(log.entries.last?.start, t0.addingTimeInterval(1060))
    }

    func testRelaunchWhileQuietToleratesTenMinutes() {
        var log = DowntimeLog()
        log.observe(.charging, at: t0.addingTimeInterval(1000), quiet: true)
        XCTAssertNil(log.launch(at: t0.addingTimeInterval(1000 + 600)))
    }

    func testUserStopSurvivesARelaunch() {
        var log = DowntimeLog()
        log.observe(.stoppedByUser, at: t0.addingTimeInterval(100))
        XCTAssertNil(log.launch(at: t0.addingTimeInterval(100 + 7200)))
        XCTAssertEqual(log.entries.count, 1)
        XCTAssertNil(log.open?.end)
    }

    func testDaySumsToTwentyFourHours() {
        var log = DowntimeLog()
        let h = 3600.0
        log.observe(nil, at: t0)
        log.observe(.disconnected, at: t0.addingTimeInterval(1 * h))
        log.observe(.charging, at: t0.addingTimeInterval(2 * h))
        log.observe(.pausedByUser, at: t0.addingTimeInterval(3 * h))
        log.observe(nil, at: t0.addingTimeInterval(3.5 * h))
        log.addSilence(2 * h, day: DowntimeTimeline.dayKey(t0, calendar: cal))
        let now = t0.addingTimeInterval(24 * h)
        let tl = DowntimeTimeline.build(log, dayOf: t0, now: now, calendar: cal)
        XCTAssertEqual(tl.total, 24 * h)
        XCTAssertEqual(tl.seconds(.disconnected), h)
        XCTAssertEqual(tl.seconds(.charging), h)
        XCTAssertEqual(tl.seconds(.pausedByUser), 0.5 * h)
        XCTAssertEqual(tl.unwantedSeconds, 2 * h)
        XCTAssertEqual(tl.recordedSeconds + tl.silenceSeconds + tl.downtimeSeconds, 24 * h, accuracy: 0.001)
        XCTAssertEqual(tl.recordedSeconds, (24 - 2.5 - 2) * h, accuracy: 0.001)
    }

    func testIntervalCrossingMidnightIsClippedAndOpenOneRunsToNow() {
        var log = DowntimeLog()
        log.observe(.disconnected, at: t0.addingTimeInterval(-3600))
        let now = t0.addingTimeInterval(7200)
        let tl = DowntimeTimeline.build(log, dayOf: t0, now: now, calendar: cal)
        XCTAssertEqual(tl.total, 7200)
        XCTAssertEqual(tl.seconds(.disconnected), 7200)
        XCTAssertEqual(tl.recordedSeconds, 0)
        let yesterday = DowntimeTimeline.build(log, dayOf: t0.addingTimeInterval(-3600), now: now, calendar: cal)
        XCTAssertEqual(yesterday.seconds(.disconnected), 3600)
    }

    func testMemoryFullIsNotDowntime() {
        var log = DowntimeLog()
        log.observe(.memoryFull, at: t0.addingTimeInterval(100))
        let tl = DowntimeTimeline.build(log, dayOf: t0, now: t0.addingTimeInterval(1100), calendar: cal)
        XCTAssertEqual(tl.downtimeSeconds, 0)
        XCTAssertEqual(tl.recordedSeconds, 1100)
    }

    func testPersistenceRoundTrip() throws {
        var log = DowntimeLog()
        log.observe(.charging, at: t0.addingTimeInterval(10))
        log.observe(nil, at: t0.addingTimeInterval(100))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("dt-\(UUID()).json")
        DowntimeFile.save(log, to: url)
        let back = DowntimeFile.load(url)
        XCTAssertEqual(back.entries.count, 1)
        XCTAssertEqual(back.entries[0].cause, .charging)
        XCTAssertEqual(back.entries[0].start, t0.addingTimeInterval(10))
        XCTAssertEqual(back.lastBeat, t0.addingTimeInterval(100))
        try? FileManager.default.removeItem(at: url)
    }
}
