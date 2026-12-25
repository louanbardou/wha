import XCTest
@testable import BraceletCore

/// Builds a band message with `frames` short frames.
func message(session: UInt32 = 1_800_000_000, seq: UInt32, index: UInt32, frames: Int, flags: UInt8 = 1,
             backlog: UInt32 = 0) -> Data {
    var d = Data()
    d.appendLE(session)
    d.appendLE(seq)
    d.appendLE(index)
    d.append(contentsOf: [flags, UInt8(frames)])
    d.appendLE(UInt16(10000))
    d.appendLE(UInt16(3))
    d.appendLE(UInt16(4))
    d.appendLE(backlog)
    for i in 0..<frames { d.append(contentsOf: [2, 0x48, UInt8(truncatingIfNeeded: seq + UInt32(i))]) }
    return d
}
func bytes(_ count: Int, _ value: UInt8 = 0xAB) -> [UInt8] { Array(repeating: value, count: count) }

class TempDirTestCase: XCTestCase {
    var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }
}

final class SegmentTests: TempDirTestCase {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000.25)

    func testRoundTripIsLossless() throws {
        let w = try SegmentWriter(directory: dir, startDate: t0, codecID: 21)
        let frames = [Data([0xB0, 1, 2]), Data([0xB0] + bytes(159))]
        for f in frames { try w.append(frame: f, at: t0.addingTimeInterval(1)) }
        try w.appendCounter(.sequenceGap, 3, at: t0)
        try w.markAfterReconnect()
        try w.close()
        let c = try SegmentReader.read(w.url)
        XCTAssertEqual(c.frames, frames)
        XCTAssertEqual(c.missingSequenceIDs, 3)
        XCTAssertTrue(c.startsAfterReconnect)
        XCTAssertEqual(c.startDate.timeIntervalSince1970, t0.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(c.lastOffsetMs, 1000)
        XCTAssertFalse(c.truncated)
    }

    func testTruncatedTailKeepsCompleteRecords() throws {
        let w = try SegmentWriter(directory: dir, startDate: t0, codecID: 21)
        try w.append(frame: Data([1, 2, 3]), at: t0)
        try w.append(frame: Data([4, 5, 6]), at: t0)
        try w.close()
        let data = try Data(contentsOf: w.url)
        for cut in 1...9 {
            let c = try SegmentReader.parse(data.dropLast(cut))
            XCTAssertEqual(c.frames, [Data([1, 2, 3])])
            XCTAssertTrue(c.truncated)
        }
        XCTAssertThrowsError(try SegmentReader.parse(data.prefix(10)))
    }

    func testSameTimestampDoesNotOverwrite() throws {
        let a = try SegmentWriter(directory: dir, startDate: t0, codecID: 21)
        let b = try SegmentWriter(directory: dir, startDate: t0, codecID: 21)
        XCTAssertNotEqual(a.url, b.url)
    }

    func makeSession(duration: TimeInterval = 300, closed: @escaping (URL) -> Void = { _ in }) -> CaptureSession {
        CaptureSession(directory: dir, segmentDuration: duration, onSegmentClosed: closed)
    }

    func feed(_ s: CaptureSession, session: UInt32 = 1_800_000_000, seq: UInt32, index: UInt32, frames: Int,
              now: Double = 0) throws {
        let packet = try XCTUnwrap(AudioPacket(message(session: session, seq: seq, index: index, frames: frames)))
        try s.ingest(packet, now: t0.addingTimeInterval(now))
    }

    func testPacketParsing() throws {
        let p = try XCTUnwrap(AudioPacket(message(seq: 70000, index: 12, frames: 3, flags: 3, backlog: 99)))
        XCTAssertEqual(p.sequence, 70000)
        XCTAssertEqual(p.index, 12)
        XCTAssertTrue(p.recording && p.full && !p.flashError)
        XCTAssertEqual(p.backlog, 99)
        XCTAssertEqual(p.frames.count, 3)
        XCTAssertEqual(p.boardDropped, 3)
        XCTAssertEqual(AudioPacket(message(seq: 0, index: 0, frames: 0, flags: 0))?.frames, [])
        XCTAssertNil(AudioPacket(Data(message(seq: 0, index: 0, frames: 2).dropLast())))
        XCTAssertNil(AudioPacket(Data(count: 23)))
        XCTAssertEqual(BraceletProtocol.command(.acknowledge, session: 0x01020304, sequence: 5),
                       Data([3, 4, 3, 2, 1, 5, 0, 0, 0]))
    }

    func testBacklogIsDatedAtCaptureTimeAndRotates() throws {
        var closed: [URL] = []
        let s = makeSession(duration: 1) { closed.append($0) }
        // Received all at once, long afterwards: splitting follows the capture time.
        try feed(s, seq: 0, index: 0, frames: 125, now: 9999)
        try s.close()
        XCTAssertEqual(closed.count, 3)
        let contents = try closed.map { try SegmentReader.read($0) }
        XCTAssertEqual(contents.map(\.frames.count).reduce(0, +), 125)
        XCTAssertEqual(contents[0].startDate.timeIntervalSince1970, 1_800_000_000, accuracy: 0.002)
        XCTAssertEqual(contents[1].startDate.timeIntervalSince1970, 1_800_000_001.012, accuracy: 0.002)
    }

    func testResendsAreDeduplicatedAndRealHolesCounted() throws {
        var closed: [URL] = []
        let s = makeSession { closed.append($0) }
        try feed(s, seq: 100, index: 0, frames: 10)
        s.connectionLost()
        try feed(s, seq: 104, index: 4, frames: 10) // partial resend after reconnection
        try feed(s, seq: 119, index: 19, frames: 2) // 5 frames lost
        try s.close()
        let c = try SegmentReader.read(closed[0])
        XCTAssertEqual(c.frames.count, 16)
        XCTAssertEqual(c.missingSequenceIDs, 5)
        XCTAssertEqual(s.stats.missingFrames, 5)
    }

    func testSoundLevelBytes() throws {
        var d = message(seq: 0, index: 0, frames: 2, flags: 129)
        d.insert(contentsOf: [42, 65, 57], at: 24)
        let p = try XCTUnwrap(AudioPacket(d))
        XCTAssertEqual(p.sound, SoundLevel(level: -42, floor: -65, threshold: -57))
        XCTAssertEqual(p.frames.count, 2)
        XCTAssertNil(AudioPacket(message(seq: 0, index: 0, frames: 0, flags: 129)))
    }

    func testSkippedSilenceIsNotALoss() throws {
        var closed: [URL] = []
        let s = makeSession { closed.append($0) }
        try feed(s, seq: 0, index: 0, frames: 10)
        try feed(s, seq: 10, index: 500, frames: 10) // 490 silence frames skipped
        try feed(s, seq: 22, index: 512, frames: 3)  // 2 frames lost
        try s.close()
        XCTAssertEqual(s.stats.silentFrames, 490)
        XCTAssertEqual(s.stats.missingFrames, 2)
        XCTAssertEqual(try SegmentReader.read(closed[0]).missingSequenceIDs, 0 + (closed.count == 1 ? 2 : 0))
    }

    func testNewSessionStartsNewSegmentAndRestartedBoardIsNotADuplicate() throws {
        var closed: [URL] = []
        let s = makeSession { closed.append($0) }
        try feed(s, session: 1_800_000_000, seq: 500, index: 0, frames: 5)
        try feed(s, session: 1_800_000_100, seq: 0, index: 0, frames: 5)
        try s.close()
        XCTAssertEqual(closed.count, 2)
        XCTAssertEqual(try SegmentReader.read(closed[1]).frames.count, 5)
        XCTAssertEqual(s.stats.missingFrames, 0)
    }

    func testNothingCapturedAfterStopIsKeptButItIsAcknowledged() throws {
        var closed: [URL] = []
        let s = makeSession { closed.append($0) }
        s.cuts[1_800_000_000] = Date(timeIntervalSince1970: 1_800_000_000 + 9.5 * BraceletProtocol.frameDurationSeconds)
        try feed(s, seq: 0, index: 0, frames: 30)
        XCTAssertEqual(try s.flushForAcknowledgement(), Acknowledgement(session: 1_800_000_000, sequence: 29))
        try s.close()
        XCTAssertEqual(try SegmentReader.read(closed[0]).frames.count, 10)
        XCTAssertEqual(s.stats.discardedAfterStop, 20)
    }

    func testIdleSegmentIsClosedForUpload() throws {
        var closed: [URL] = []
        let s = makeSession { closed.append($0) }
        try feed(s, seq: 0, index: 0, frames: 3, now: 0)
        try s.closeIfIdle(now: t0.addingTimeInterval(9))
        XCTAssertTrue(closed.isEmpty)
        try s.closeIfIdle(now: t0.addingTimeInterval(11))
        XCTAssertEqual(closed.count, 1)
    }
}

final class RetentionTests: TempDirTestCase {
    func testPolicy() {
        let now = Date()
        XCTAssertFalse(RetentionPolicy.isExpired(modified: now.addingTimeInterval(-86400 * 6), now: now, days: 7))
        XCTAssertTrue(RetentionPolicy.isExpired(modified: now.addingTimeInterval(-86400 * 8), now: now, days: 7))
        XCTAssertFalse(RetentionPolicy.isExpired(modified: .distantPast, now: now, days: 0))
    }

    func testPurgeSkipsActiveFileAndBackupExclusion() throws {
        let store = try RecordingStore(directory: dir.appendingPathComponent("Recordings"))
        let values = try URL(fileURLWithPath: store.directory.path).resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
        let old = try SegmentWriter(directory: store.directory, startDate: Date(), codecID: 21)
        try old.close()
        let active = try SegmentWriter(directory: store.directory, startDate: Date(), codecID: 21)
        let later = Date().addingTimeInterval(86400 * 10)
        // Never purged until the server has confirmed.
        XCTAssertEqual(try store.purge(retentionDays: 7, now: later, keeping: active.url), 0)
        UploadMarker.markSent(old.url)
        UploadMarker.markSent(active.url)
        XCTAssertEqual(try store.purge(retentionDays: 7, now: later, keeping: active.url), 1)
        XCTAssertEqual(try store.segmentURLs().map(\.lastPathComponent), [active.url.lastPathComponent])
        XCTAssertFalse(UploadMarker.isSent(old.url))
    }
}

final class AudioExportTests: TempDirTestCase {
    func fixturePackets() throws -> [Data] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "sine440", withExtension: "opuspackets",
                                                  subdirectory: "Fixtures"))
        let b = [UInt8](try Data(contentsOf: url))
        var i = 0, packets: [Data] = []
        while i + 2 <= b.count {
            let n = Int(b[i]) | Int(b[i + 1]) << 8
            packets.append(Data(b[(i + 2)..<(i + 2 + n)]))
            i += 2 + n
        }
        return packets
    }

    func testTOCDuration() throws {
        let packets = try fixturePackets()
        XCTAssertEqual(packets.count, 50)
        XCTAssertTrue(packets.allSatisfy { OpusPacket.samples48k($0) == 960 })
        XCTAssertNil(OpusPacket.samples48k(Data()))
    }

    func testNativeDecodeOfSine() throws {
        let pcm = try OpusDecoder.decodePCM16(packets: fixturePackets())
        XCTAssertEqual(Double(pcm.count), 16000, accuracy: 160)
        let middle = Array(pcm[1600..<14400])
        let rms = (middle.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(middle.count)).squareRoot()
        XCTAssertEqual(rms, 8000 / 2.0.squareRoot(), accuracy: 600)
        let crossings = zip(middle, middle.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
        XCTAssertEqual(Double(crossings) / 0.8, 440, accuracy: 4)
    }

    func testWAVHeader() {
        let d = WAVWriter.data(samples: [1, -1])
        XCTAssertEqual(d.count, 48)
        XCTAssertEqual(Array(d.suffix(4)), [1, 0, 0xFF, 0xFF])
    }

    func testOggStructure() throws {
        let packets = try fixturePackets()
        let ogg = OggOpusWriter.data(packets: packets)
        var i = 0, pages = 0, lastGranule: UInt64 = 0, lastFlags: UInt8 = 0
        let b = [UInt8](ogg)
        while i < b.count {
            XCTAssertEqual(Array(b[i..<i + 4]), Array("OggS".utf8))
            let segments = Int(b[i + 26])
            let length = 27 + segments + b[(i + 27)..<(i + 27 + segments)].reduce(0) { $0 + Int($1) }
            var page = Data(b[i..<i + length])
            let stored = (0..<4).reduce(UInt32(0)) { $0 | UInt32(b[i + 22 + $1]) << (8 * $1) }
            page.replaceSubrange(22..<26, with: [0, 0, 0, 0])
            XCTAssertEqual(OggOpusWriter.checksum(page), stored)
            lastGranule = (0..<8).reduce(UInt64(0)) { $0 | UInt64(b[i + 6 + $1]) << (8 * $1) }
            lastFlags = b[i + 5]
            pages += 1
            i += length
        }
        XCTAssertEqual(pages, 3) // OpusHead, OpusTags, 1 page of 50 packets
        XCTAssertEqual(lastGranule, 48000)
        XCTAssertEqual(lastFlags, 0x04)
        // Control export for an external check (ffmpeg) if requested.
        if let path = ProcessInfo.processInfo.environment["EXPORT_DIR"] {
            try ogg.write(to: URL(fileURLWithPath: path).appendingPathComponent("sine.ogg"))
        }
    }
}
