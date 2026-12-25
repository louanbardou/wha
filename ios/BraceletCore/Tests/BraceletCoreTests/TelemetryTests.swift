import XCTest
@testable import BraceletCore

final class TelemetryTests: XCTestCase {
    private func sample(at: Int) -> TelemetryRecord {
        var r = TelemetryRecord()
        r.at = at; r.link = "ready"; r.state = "listening"; r.battery = 80; r.backlogSeconds = 0
        return r
    }

    func testReasons() {
        let first = sample(at: 1000)
        XCTAssertEqual(first.reason(after: nil), "change")
        XCTAssertNil(sample(at: 1100).reason(after: first))
        XCTAssertEqual(sample(at: 1300).reason(after: first), "tick")
        var still = sample(at: 1001); still.state = "still"
        XCTAssertEqual(still.reason(after: first), "change")
        var late = sample(at: 1002); late.backlogSeconds = 90
        XCTAssertEqual(late.reason(after: first), "change")
        var later = late; later.at = 1070
        XCTAssertEqual(later.reason(after: late), "tick")
    }

    func testQueueSurvivesAndEmpties() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("t.jsonl")
        var queue = TelemetryQueue(url: url)
        for i in 0..<250 { queue.append(sample(at: i)) }
        var again = TelemetryQueue(url: url)
        XCTAssertEqual(again.records.count, 250)
        again.remove(again.next)
        XCTAssertEqual(TelemetryQueue(url: url).records.map(\.at), Array(200..<250))
    }

    func testNamesSentToService() throws {
        var r = sample(at: 5); r.flashError = false; r.micOff = 3; r.cut = "link_lost"; r.awaySeconds = 12
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(r)) as? [String: Any])
        XCTAssertTrue(["flash_error", "mic_off", "backlog_s", "away_s", "cut"].allSatisfy { object[$0] != nil })
    }

    /// With `tools/test_account.sh`: the real service, run locally.
    func testRealServiceAcceptsABatch() async throws {
        guard let base = ProcessInfo.processInfo.environment["WHA_TEST_SYNC"].flatMap(URL.init(string:)) else { throw XCTSkip("no service") }
        let client = AccountClient(base: base)
        let token = try await client.signUp(email: "tele-\(UUID().uuidString.prefix(8))@example.test", password: "test-password",
                                            invite: "test-invite", device: "test")
        var r = sample(at: Int(Date().timeIntervalSince1970)); r.why = "launch"
        try await client.sendTelemetry([r], token: token, device: "test", app: "1.0")
        do { try await client.sendTelemetry([r], token: "wrong", device: "test", app: "1.0"); XCTFail() }
        catch { XCTAssertEqual(error as? AccountError, .wrongCredentials) }
    }
}
