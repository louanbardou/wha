import XCTest
@testable import BraceletCore

final class AgentAccessTests: XCTestCase {
    func testRequests() {
        let client = AgentAccessClient()
        let status = client.statusRequest(token: "t")
        XCTAssertEqual(status.url?.absoluteString, "https://example.com/bracelet/api/agent")
        XCTAssertEqual(status.httpMethod, "GET")
        XCTAssertNil(status.httpBody)
        XCTAssertEqual(status.value(forHTTPHeaderField: "Authorization"), "Bearer t")
        XCTAssertEqual(client.createRequest(token: "t").httpMethod, "POST")
        XCTAssertEqual(client.createRequest(token: "t").httpBody, Data("{}".utf8))
        XCTAssertEqual(client.deleteRequest(token: "t").url?.absoluteString, "https://example.com/bracelet/api/agent/delete")
    }

    func testReplies() throws {
        func reply(_ status: Int, _ body: String) throws -> [String: Any] {
            try AgentAccessClient.reply(status: status, data: Data(body.utf8))
        }
        XCTAssertTrue(try AgentAccessClient.isSet(reply(200, #"{"set":true}"#)))
        XCTAssertEqual(try AgentAccessClient.key(reply(200, #"{"key":"wha_abc"}"#)), "wha_abc")
        XCTAssertThrowsError(try AgentAccessClient.key(reply(200, #"{"key":""}"#)))
        XCTAssertThrowsError(try reply(401, "{}")) { XCTAssertEqual($0 as? AgentAccessError, .signIn) }
        XCTAssertThrowsError(try reply(503, "{}")) { XCTAssertEqual($0 as? AgentAccessError, .notReady) }
        XCTAssertThrowsError(try reply(404, "{}")) { XCTAssertEqual($0 as? AgentAccessError, .server(404)) }
    }

    func testInstructions() {
        let key = "wha_0123456789abcdef"
        let text = AgentInstructions.text(key: key)
        XCTAssertTrue(text.contains("Authorization: Bearer \(key)"))
        XCTAssertTrue(text.contains("https://example.com/wha/ia/"))
        XCTAssertTrue(text.contains("https://example.com/wha/tasks/next"))
        XCTAssertFalse(AgentInstructions.masked(key: key).contains("456789"))
    }
}

final class PhoneAudioTests: XCTestCase {
    private func discards(_ type: String, _ name: String = "x", other: Bool = true,
                          marks: [String: AudioOutput.Mark] = [:]) -> Bool {
        PhoneAudio.discards(otherAudio: other, outputs: [.init(type: type, name: name)], marks: marks)
    }

    func testEveryOutputButHeadphonesCounts() {
        for type in ["Speaker", "Receiver", "BluetoothA2DPOutput", "BluetoothLE", "BluetoothHFP", "CarAudio", "AirPlay",
                     "HDMIOutput", "USBAudio", "LineOut", "", "Unknown"] {
            XCTAssertTrue(discards(type, "Living room"), type)
        }
        XCTAssertTrue(PhoneAudio.discards(otherAudio: true, outputs: []))
        XCTAssertFalse(discards("Headphones"))
        XCTAssertFalse(discards("BluetoothA2DPOutput", "AirPods Pro"))
        XCTAssertFalse(discards("BluetoothA2DPOutput", "Headset", marks: ["Headset": .headphones]))
        XCTAssertTrue(discards("Headphones", "Jack", marks: ["Jack": .speaker]))
    }

    /// Without sound from another app (this app's own sounds do not count), nothing is deleted.
    func testNothingWithoutOtherAudio() {
        XCTAssertFalse(discards("Speaker", other: false))
        var log = PhoneAudioLog()
        for t in [0, 5000, 10_000] { log.record(discarding: false, output: "iPhone speaker", at: t) }
        XCTAssertEqual(log.intervals, [])
    }

    func testPeriodsKeepOneSecondAtEachKnownEdge() {
        var log = PhoneAudioLog()
        for t in [10_000, 15_000, 20_000] { log.record(discarding: true, output: "iPhone speaker", at: t) }
        // Ongoing: no end yet.
        XCTAssertEqual(log.intervals, [MsInterval(11_000, 20_000)])
        log.record(discarding: false, output: "iPhone speaker", at: 22_000)
        XCTAssertEqual(log.intervals, [MsInterval(11_000, 19_000)])
        log.record(discarding: true, output: "JBL", at: 23_000)
        XCTAssertEqual(log.intervals, [MsInterval(11_000, 19_000)])  // a single reading asserts nothing
        log.record(discarding: true, output: "Car", at: 40_000)
        XCTAssertEqual(log.intervals, [MsInterval(11_000, 19_000), MsInterval(24_000, 40_000)])
        XCTAssertEqual(log.cause(from: 24_000, to: 40_000), "Audio playing on iPhone: Car, JBL")
    }

    func testNothingIsClaimedAcrossAGap() {
        var log = PhoneAudioLog()
        for t in [0, 10_000, 40_001, 50_000] { log.record(discarding: true, output: "iPhone speaker", at: t) }
        XCTAssertEqual(log.intervals, [MsInterval(1000, 9000), MsInterval(41_001, 50_000)])
        log.record(discarding: true, output: "iPhone speaker", at: 80_000)  // exactly 30 s: still the same one
        XCTAssertEqual(log.intervals.last, MsInterval(41_001, 80_000))
    }

    func testTheLogSurvivesARestart() throws {
        var log = PhoneAudioLog()
        for t in [0, 5000] { log.record(discarding: true, output: "iPhone speaker", at: t) }
        XCTAssertEqual(try JSONDecoder().decode(PhoneAudioLog.self, from: JSONEncoder().encode(log)), log)
    }

    func testPartsCanBeLeftForTheSpotifyCheck() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let writer = try SegmentWriter(directory: directory, startDate: start, codecID: 20)
        for i in 0..<100 { try writer.append(frame: Data([1, 2, 3]), at: start.addingTimeInterval(Double(i) * 0.1)) }
        try writer.synchronize()
        let ms = 1_800_000_000_000
        let result = try XCTUnwrap(SegmentTrim.cut(Data(contentsOf: writer.url), removing: [MsInterval(ms + 3000, ms + 6000)]))
        let parts = try SegmentTrim.replace(writer.url, with: result, checked: false)
        XCTAssertEqual(parts.count, 2)
        XCTAssertFalse(parts.contains(where: MusicMarker.isChecked))
        // A second pass removes nothing more.
        for part in parts { XCTAssertNil(try SegmentTrim.cut(Data(contentsOf: part), removing: [MsInterval(ms + 3000, ms + 6000)])) }
    }

    func testTwoRemovalsAtTheSameTimeKeepTheirOwnLine() {
        var log = RemovalLog()
        log.record(atMs: 1000, seconds: 2, cause: "a")
        log.record(atMs: 1000, seconds: 3, cause: "b")
        XCTAssertEqual(Set(log.entries.map(\.id)).count, 2)
    }
}
