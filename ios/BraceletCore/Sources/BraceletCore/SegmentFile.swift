import Foundation

/// Raw `.bseg` format, append-only and tolerant of a truncated end (app killed while writing).
///
///     header (16 bytes) : "BRAS" | version u8=1 | codec u8 | reserved u16 | Unix start in ms u64
///     record            : type u8 | length u16 | offset in ms from the start u32 | payload
///
/// All integers are little-endian. Opus frames are stored as received.
public enum SegmentRecordType: UInt8 {
    case opusFrame = 1
    /// payload: u32, missing sequence identifiers
    case sequenceGap = 2
    /// payload: u32, missing frames estimated from the clock (written at close)
    case clockDeficit = 3
    /// Start of a segment after an automatic reconnection: the first frames (<= 33) may date from the outage.
    case afterReconnect = 4
    /// payload: u32, frames dropped because incomplete or orphaned (written at close)
    case discardedFragments = 5
}

public struct SegmentContents: Equatable {
    public var startDate: Date
    public var codecID: UInt8
    public var frames: [Data] = []
    public var missingSequenceIDs = 0
    public var clockMissingFrames = 0
    public var discardedFragments = 0
    public var startsAfterReconnect = false
    public var lastOffsetMs: UInt32 = 0
    public var truncated = false
    public var audioDuration: TimeInterval { Double(frames.count) * BraceletProtocol.frameDurationSeconds }
}

public enum SegmentError: Error { case badHeader }

public final class SegmentWriter {
    public static let fileExtension = "bseg"
    public let url: URL
    public let startDate: Date
    public private(set) var frameCount = 0
    private let handle: FileHandle

    public init(directory: URL, startDate: Date, codecID: UInt8, protection: FileProtectionType? = nil) throws {
        self.startDate = startDate
        let base = "rec_" + Self.stamp(startDate)
        var candidate = directory.appendingPathComponent(base).appendingPathExtension(Self.fileExtension)
        var n = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(base)_\(n)").appendingPathExtension(Self.fileExtension)
            n += 1
        }
        url = candidate

        var header = Data("BRAS".utf8)
        header.append(contentsOf: [1, codecID, 0, 0])
        header.appendLE(UInt64(max(0, startDate.timeIntervalSince1970 * 1000)))

        var attributes: [FileAttributeKey: Any] = [:]
        if let protection { attributes[.protectionKey] = protection }
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: attributes) else {
            throw CocoaError(.fileWriteUnknown)
        }
        handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: header)
    }

    public func append(frame: Data, at date: Date) throws {
        try write(.opusFrame, frame, at: date)
        frameCount += 1
    }

    public func appendCounter(_ type: SegmentRecordType, _ value: Int, at date: Date) throws {
        var payload = Data()
        payload.appendLE(UInt32(clamping: value))
        try write(type, payload, at: date)
    }

    public func markAfterReconnect() throws { try write(.afterReconnect, Data(), at: startDate) }

    public func synchronize() throws { try handle.synchronize() }

    public func close() throws {
        try handle.synchronize()
        try handle.close()
    }

    private func write(_ type: SegmentRecordType, _ payload: Data, at date: Date) throws {
        var record = Data([type.rawValue])
        record.appendLE(UInt16(payload.count))
        record.appendLE(UInt32(clamping: Int(max(0, date.timeIntervalSince(startDate) * 1000))))
        record.append(payload)
        try handle.write(contentsOf: record)
    }

    static func stamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd_HHmmss_SSS"
        return f.string(from: date)
    }
}

public enum SegmentReader {
    public static func read(_ url: URL) throws -> SegmentContents {
        try parse(Data(contentsOf: url))
    }

    public static func parse(_ data: Data) throws -> SegmentContents {
        let b = [UInt8](data)
        guard b.count >= 16, Array(b[0..<4]) == Array("BRAS".utf8), b[4] == 1 else { throw SegmentError.badHeader }
        func le(_ at: Int, _ n: Int) -> UInt64 { (0..<n).reduce(0) { $0 | UInt64(b[at + $1]) << (8 * $1) } }
        var result = SegmentContents(startDate: Date(timeIntervalSince1970: Double(le(8, 8)) / 1000), codecID: b[5])
        var i = 16
        while i < b.count {
            guard i + 7 <= b.count else { result.truncated = true; break }
            let length = Int(le(i + 1, 2))
            let offset = UInt32(le(i + 3, 4))
            let start = i + 7
            guard start + length <= b.count else { result.truncated = true; break }
            result.lastOffsetMs = max(result.lastOffsetMs, offset)
            let counter = length == 4 ? Int(le(start, 4)) : 0
            switch SegmentRecordType(rawValue: b[i]) {
            case .opusFrame: result.frames.append(Data(b[start..<start + length]))
            case .sequenceGap: result.missingSequenceIDs += counter
            case .clockDeficit: result.clockMissingFrames += counter
            case .discardedFragments: result.discardedFragments += counter
            case .afterReconnect: result.startsAfterReconnect = true
            case nil: break // unknown type: ignored
            }
            i = start + length
        }
        return result
    }
}

extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
