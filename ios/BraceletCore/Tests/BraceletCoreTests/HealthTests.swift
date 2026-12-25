import XCTest
@testable import BraceletCore

final class HealthTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_795_900_000)

    private func decode(_ json: String) throws -> HealthReport { try HealthReport.decode(Data(json.utf8)) }

    func testDecodesTheServerReport() throws {
        let report = try decode("""
        {"state":"problem","checked_at":"2026-11-29T10:26:22Z",
         "problems":[{"code":"export_late","message":"Export is late","since":"2026-11-29T09:00:00Z"}],
         "info":{"export":{"last_success_at":"2026-11-28T09:51:49Z","last_run_ok":true,"sources":{"mail":"2026-11-29T09:48:33Z"}},
                 "voice":{"last_segment_at":null,"last_transcribed_at":"2026-11-29T10:25:12Z","segments_waiting":0},
                 "overview":{"last_trigger_at":"2026-11-29T08:20:43Z"},"muse":{"pending":0}}}
        """)
        XCTAssertEqual(report.problems.map(\.code), ["export_late"])
        XCTAssertNotNil(report.problems[0].since)
        XCTAssertNotNil(report.lastExport)
        XCTAssertNil(report.lastSegment)
        XCTAssertEqual(report.sources.keys.sorted(), ["mail"])
    }

    func testStaleReportFromTheServerAndOddDetailsStillShowTheProblem() throws {
        let report = try decode("""
        {"state":"problem","checked_at":null,"problems":[{"code":"health_stale","message":"The check is no longer running","since":null}],"info":{"voice":7}}
        """)
        XCTAssertEqual(report.problems.map(\.code), ["health_stale"])
        XCTAssertEqual(try decode(#"{"state":"problem","problems":[]}"#).problems.map(\.code), ["unknown"])
        XCTAssertThrowsError(try decode(#"{"error":"unauthorized"}"#))
    }

    func testAnOldReportIsAProblem() {
        func codes(_ age: TimeInterval) -> [String] {
            HealthState.checkedStale(HealthReport(checkedAt: now.addingTimeInterval(-age), problems: []), at: now)
                .problems.map(\.code)
        }
        XCTAssertEqual(codes(19 * 60), [])
        XCTAssertEqual(codes(21 * 60), ["health_stale"])
    }

    func testUnreachableNeedsSeveralSpreadFailures() {
        var state = HealthState()
        state.succeeded(HealthReport(checkedAt: now, problems: []))
        state.failed(.network, at: now)
        state.failed(.network, at: now.addingTimeInterval(1))
        state.failed(.network, at: now.addingTimeInterval(2))
        XCTAssertEqual(state.problems(at: now), [])
        state.failed(.server(503), at: now.addingTimeInterval(11 * 60))
        XCTAssertEqual(state.problems(at: now).map(\.code), ["server_unreachable"])
        state.succeeded(HealthReport(checkedAt: now, problems: []))
        XCTAssertEqual(state.problems(at: now), [])
    }

    func testOfflineAndLongAbsencesDoNotCount() {
        var state = HealthState()
        for i in 0..<10 { state.failed(.offline, at: now.addingTimeInterval(Double(i) * 600)) }
        for i in 0..<10 { state.failed(.network, at: now.addingTimeInterval(Double(i) * 2 * 3600)) }
        XCTAssertEqual(state.failures, 1)
        XCTAssertEqual(state.problems(at: now), [])
    }

    func testAKnownProblemStaysWhileTheServerCannotBeRead() {
        var state = HealthState()
        state.succeeded(HealthReport(checkedAt: now, problems: [.init(code: "muse_stuck", message: "m")]))
        state.failed(.network, at: now)
        XCTAssertEqual(state.problems(at: now).map(\.code), ["muse_stuck"])
    }

    func testOneNotificationPerProblemPerDay() throws {
        let a = HealthReport.Problem(code: "a", message: "A"), b = HealthReport.Problem(code: "b", message: "B")
        var log = HealthNotificationLog()
        XCTAssertEqual(log.unannounced([a], day: "d1"), [a])
        log.announced([a], day: "d1")
        XCTAssertEqual(log.unannounced([a, b], day: "d1"), [b])
        log = try JSONDecoder().decode(HealthNotificationLog.self, from: JSONEncoder().encode(log))
        XCTAssertEqual(log.unannounced([a], day: "d1"), [])
        XCTAssertEqual(log.unannounced([a], day: "d2"), [a])
    }
}
