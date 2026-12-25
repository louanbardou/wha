import Foundation

public struct SessionStats: Equatable {
    public var framesSaved = 0
    /// Silence frames the band deliberately did not send.
    public var silentFrames = 0
    /// Microphone-off time (still, pause) announced by the band: included in the position jumps.
    public var micOffFrames = 0
    public var skippedSilenceFrames: Int { max(silentFrames - micOffFrames, 0) }
    /// Gaps within a session: frames permanently lost.
    public var missingFrames = 0
    public var malformed = 0
    /// Frames captured after Pause or Stop was pressed (band out of range): discarded.
    public var discardedAfterStop = 0
    public var boardDropped = 0
    public var misaligned = 0
    public var maxEncodeMicroseconds = 0
    public init() {}
}

public struct Acknowledgement: Equatable {
    public var session: UInt32
    public var sequence: UInt32
}

/// Writes the frames received from the band, live or catching up, into segments dated at capture time.
/// Not thread-safe: every call must come from the same thread (the main thread in the app).
public final class CaptureSession {
    public var segmentDuration: TimeInterval
    /// For a session stopped by the user: nothing captured after this time is kept.
    public var cuts: [UInt32: Date] = [:]
    private let directory: URL
    private let protection: FileProtectionType?
    private let onSegmentClosed: (URL) -> Void
    private let onSegmentOpened: (URL) -> Void
    private var writer: SegmentWriter?
    private var writerSession: UInt32 = 0
    private var lastWrite = Date.distantPast
    private var last: (session: UInt32, sequence: UInt32, index: UInt32)?
    private var durable: Acknowledgement?
    private var nextSegmentFollowsReconnect = false
    public private(set) var stats = SessionStats()
    public var activeSegmentURL: URL? { writer?.url }

    public init(directory: URL, segmentDuration: TimeInterval, protection: FileProtectionType? = nil,
                onSegmentOpened: @escaping (URL) -> Void = { _ in },
                onSegmentClosed: @escaping (URL) -> Void = { _ in }) {
        self.directory = directory
        self.segmentDuration = segmentDuration
        self.protection = protection
        self.onSegmentOpened = onSegmentOpened
        self.onSegmentClosed = onSegmentClosed
    }

    /// - Parameter now: reception time (only used to close a segment left without data).
    public func ingest(_ packet: AudioPacket, now: Date) throws {
        stats.boardDropped = Int(packet.boardDropped)
        stats.misaligned = Int(packet.misaligned)
        stats.maxEncodeMicroseconds = max(stats.maxEncodeMicroseconds, Int(packet.encodeMicroseconds))
        for (k, frame) in packet.frames.enumerated() {
            let sequence = packet.sequence &+ UInt32(k)
            let index = packet.index &+ UInt32(k)
            // Same session: numbers only go up; anything below is a resend already written.
            if let last, last.session == packet.session, sequence <= last.sequence { continue }
            var gap = 0
            // A jump in sequence number is a loss; a jump in position without one is silence.
            if let last, last.session == packet.session {
                gap = Int(sequence - last.sequence - 1)
                if index > last.index { stats.silentFrames += max(Int(index - last.index) - Int(sequence - last.sequence), 0) }
            }
            let date = BraceletProtocol.date(session: packet.session, index: index)
            if let cut = cuts[packet.session], date > cut {
                stats.discardedAfterStop += 1
            } else {
                try write(frame, session: packet.session, date: date, gap: gap, now: now)
            }
            last = (packet.session, sequence, index)
        }
    }

    private func write(_ frame: Data, session: UInt32, date: Date, gap: Int, now: Date) throws {
        if let w = writer, session != writerSession || date.timeIntervalSince(w.startDate) >= segmentDuration {
            try closeSegment()
        }
        if writer == nil {
            let w = try SegmentWriter(directory: directory, startDate: date, codecID: BraceletProtocol.codecID,
                                      protection: protection)
            writer = w
            writerSession = session
            onSegmentOpened(w.url)
            if nextSegmentFollowsReconnect {
                try w.markAfterReconnect()
                nextSegmentFollowsReconnect = false
            }
        }
        guard let writer else { return }
        if gap > 0 {
            try writer.appendCounter(.sequenceGap, gap, at: date)
            stats.missingFrames += gap
        }
        try writer.append(frame: frame, at: date)
        stats.framesSaved += 1
        lastWrite = now
    }

    /// Forces the write to disk, then tells the band up to where it may free its memory.
    /// On a write error, no new acknowledgement is produced.
    public func flushForAcknowledgement() throws -> Acknowledgement? {
        try writer?.synchronize()
        if let last { durable = Acknowledgement(session: last.session, sequence: last.sequence) }
        return durable
    }

    /// Closes a segment left without data, so that it can be uploaded to the server.
    public func closeIfIdle(now: Date, after seconds: TimeInterval = 10) throws {
        if writer != nil, now.timeIntervalSince(lastWrite) >= seconds { try closeSegment() }
    }

    public func connectionLost() { nextSegmentFollowsReconnect = true }

    public func resetStats() { stats = SessionStats() }

    public func noteMicOff(_ frames: Int) { stats.micOffFrames += frames }

    public func close() throws { try closeSegment() }

    private func closeSegment() throws {
        guard let w = writer else { return }
        writer = nil
        defer { onSegmentClosed(w.url) }
        try w.close()
    }
}
