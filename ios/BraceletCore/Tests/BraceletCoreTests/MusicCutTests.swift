import XCTest
@testable import BraceletCore

final class MusicCutTests: XCTestCase {
    func testOutputs() {
        func c(_ type: String, _ name: String = "x", _ marks: [String: AudioOutput.Mark] = [:]) -> AudioOutput {
            AudioOutput.classify(portType: type, name: name, marks: marks)
        }
        XCTAssertEqual(c("Speaker"), .phoneSpeaker)
        XCTAssertEqual(c("Receiver"), .phoneSpeaker)
        XCTAssertEqual(c("BluetoothA2DPOutput", "AirPods Pro"), .headphones)
        XCTAssertEqual(c("BluetoothHFP", "Sam's AirPods"), .headphones)
        for type in ["Headphones", "AirPlay", "CarAudio", "HDMIOutput", "USBAudio", "LineOut", "BluetoothA2DPOutput", "BluetoothLE"] {
            XCTAssertEqual(c(type, "Living room"), .externalSpeaker, type)
        }
        XCTAssertEqual(c("BluetoothA2DPOutput", "Headset", ["Headset": .headphones]), .headphones)
        XCTAssertEqual(c(""), .unknown)
        XCTAssertEqual(AudioOutput.combined([.externalSpeaker, .headphones]), .headphones)
        XCTAssertEqual(AudioOutput.combined([.externalSpeaker, .phoneSpeaker]), .unknown)
        XCTAssertEqual(AudioOutput.combined([]), .unknown)
    }

    func testRouteLogAffirmsNothingAcrossGapsOrChanges() {
        var log = RouteLog()
        for t in [0, 5000, 10_000] { log.record(.externalSpeaker, at: t) }
        log.record(.headphones, at: 15_000)
        log.record(.externalSpeaker, at: 20_000)
        log.record(.externalSpeaker, at: 100_000)  // too far: new period
        XCTAssertEqual(log.externalSpeaker, [MsInterval(0, 10_000)])
        log.record(.externalSpeaker, at: 110_000)
        XCTAssertEqual(log.externalSpeaker, [MsInterval(0, 10_000), MsInterval(100_000, 110_000)])
    }

    private func report(_ spans: [(Int, Int, String)]) -> MusicReport {
        MusicReport(seen_ms: nil, spans: spans.map { .init(start_ms: $0.0, end_ms: $0.1, device_type: $0.2) })
    }

    func testOnlyMusicOnASpeakerIsCut() {
        let route = [MsInterval(10_000, 40_000)]
        XCTAssertEqual(MusicCut.intervals(report([(0, 60_000, "Smartphone")]), phoneOnSpeaker: route), [MsInterval(11_000, 39_000)])
        XCTAssertEqual(MusicCut.intervals(report([(0, 60_000, "Smartphone")]), phoneOnSpeaker: []), [])
        XCTAssertEqual(MusicCut.intervals(report([(0, 60_000, "Computer")]), phoneOnSpeaker: []), [MsInterval(1000, 59_000)])
        XCTAssertEqual(MusicCut.intervals(report([(0, 60_000, "")]), phoneOnSpeaker: route), [])
        XCTAssertEqual(MusicCut.intervals(report([(0, 60_000, "Speaker")]), phoneOnSpeaker: []), [MsInterval(1000, 59_000)])
    }

    func testAPauseOfTenSecondsStaysAndATrackChangeDoesNot() {
        let paused = MusicCut.intervals(report([(0, 30_000, "Speaker"), (40_000, 70_000, "Speaker")]), phoneOnSpeaker: [])
        XCTAssertEqual(paused, [MsInterval(1000, 29_000), MsInterval(41_000, 69_000)])
        let chained = MusicCut.intervals(report([(0, 30_000, "Speaker"), (30_800, 60_000, "Speaker")]), phoneOnSpeaker: [])
        XCTAssertEqual(chained, [MsInterval(1000, 59_000)])
    }

    func testRemovalsAreRememberedWithTheirCause() {
        var route = RouteLog()
        route.record(.externalSpeaker, name: "JBL Flip 6", at: 0)
        route.record(.externalSpeaker, name: "JBL Flip 6", at: 5000)
        XCTAssertEqual(MusicCut.cause(report([(0, 9000, "Smartphone")]), route: route, from: 0, to: 5000), "iPhone output: JBL Flip 6")
        XCTAssertEqual(MusicCut.cause(report([(0, 9000, "TV")]), route: route, from: 0, to: 5000), "Spotify device: TV")
        var log = RemovalLog()
        for n in 0..<(RemovalLog.limit + 2) { log.record(atMs: n, seconds: 1, cause: "x") }
        XCTAssertEqual(log.entries.count, RemovalLog.limit)
        XCTAssertEqual(log.entries.first?.atMs, RemovalLog.limit + 1)
        XCTAssertEqual(log.totalSeconds, Double(RemovalLog.limit + 2))
    }

    func testAllThreeConditionsAreNeeded() {
        func c(_ r: MusicReport?, on: Bool = true, _ output: AudioOutput = .externalSpeaker, now: Int = 105_000) -> MusicCut.Conditions {
            MusicCut.conditions(r, filterOn: on, output: output, now: now)
        }
        let phone = MusicReport(seen_ms: 100_000, spans: [.init(start_ms: 50_000, end_ms: 100_000, device_type: "Smartphone")])
        XCTAssertTrue(c(phone).deletes)
        XCTAssertFalse(c(phone, on: false).deletes)
        XCTAssertFalse(c(phone, .headphones).deletes)
        XCTAssertFalse(c(phone, .phoneSpeaker).deletes)
        XCTAssertFalse(c(phone, .unknown).deletes)
        XCTAssertEqual(c(phone, now: 200_000).playing, nil)
        XCTAssertEqual(c(nil).playing, nil)
        let stopped = MusicReport(seen_ms: 100_000, spans: [.init(start_ms: 50_000, end_ms: 80_000, device_type: "Speaker")])
        XCTAssertEqual(c(stopped).playing, false)
        XCTAssertFalse(c(stopped).deletes)
        let tv = MusicReport(seen_ms: 100_000, spans: [.init(start_ms: 50_000, end_ms: 100_000, device_type: "TV")])
        XCTAssertTrue(c(tv, .headphones).deletes)
        // The iPhone no longer plays anything: immediate stop for the phone, no effect for another device.
        func quiet(_ r: MusicReport) -> MusicCut.Conditions {
            MusicCut.conditions(r, filterOn: true, output: .externalSpeaker, now: 105_000, phoneAudio: false)
        }
        XCTAssertEqual(quiet(phone).playing, false)
        XCTAssertTrue(quiet(tv).deletes)
    }

    private func segment(at start: Int, offsets: [Int], in directory: URL) throws -> URL {
        let date = Date(timeIntervalSince1970: Double(start) / 1000)
        let writer = try SegmentWriter(directory: directory, startDate: date, codecID: BraceletProtocol.codecID)
        try writer.markAfterReconnect()
        for (n, offset) in offsets.enumerated() {
            try writer.append(frame: Data([UInt8(n)]), at: date.addingTimeInterval(Double(offset) / 1000))
        }
        try writer.close()
        return writer.url
    }

    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testCutSplitsAndKeepsTimes() throws {
        let directory = try folder()
        let url = try segment(at: 1_000_000, offsets: [0, 1000, 5000, 6000, 20_000, 21_000], in: directory)
        let result = try XCTUnwrap(SegmentTrim.cut(Data(contentsOf: url), removing: [MsInterval(1_004_000, 1_010_000)]))
        XCTAssertEqual(result.removedFrames, 2)
        let parts = try result.parts.map { try SegmentReader.parse($0.data) }
        XCTAssertEqual(parts.map { $0.frames.map { $0[0] } }, [[0, 1], [4, 5]])
        XCTAssertEqual(parts.map { $0.startDate.timeIntervalSince1970 }, [1000, 1020])
        XCTAssertEqual(parts.map(\.lastOffsetMs), [1000, 1000])
        XCTAssertEqual(parts.map(\.startsAfterReconnect), [false, false])

        let written = try SegmentTrim.replace(url, with: result)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path) && !written.contains(url))
        XCTAssertEqual(written.count, 2)
        XCTAssertTrue(written.allSatisfy(MusicMarker.isChecked))
        let left = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".bseg") }
        XCTAssertEqual(left.count, 2)
    }

    func testNothingToCutAndEverythingCut() throws {
        let directory = try folder()
        let url = try segment(at: 1_000_000, offsets: [0, 1000], in: directory)
        XCTAssertNil(try SegmentTrim.cut(Data(contentsOf: url), removing: [MsInterval(2_000_000, 3_000_000)]))
        let all = try XCTUnwrap(SegmentTrim.cut(Data(contentsOf: url), removing: [MsInterval(0, 3_000_000)]))
        XCTAssertTrue(all.parts.isEmpty)
        XCTAssertEqual(try SegmentTrim.replace(url, with: all), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testReportDecodes() throws {
        let json = #"{"seen_ms": 5, "spans": [{"start_ms": 1, "end_ms": 2, "device_type": "Speaker"}]}"#
        XCTAssertEqual(try JSONDecoder().decode(MusicReport.self, from: Data(json.utf8)),
                       report([(1, 2, "Speaker")]).with(seen: 5))
    }
}

private extension MusicReport {
    func with(seen: Int) -> MusicReport { MusicReport(seen_ms: seen, spans: spans) }
}
