import Foundation

/// Gestures V1: band state, markers and microphone-off time.

public enum BoardState: UInt8, Equatable {
    case off = 0, listening, still, paused
    /// Microphone off: status messages then only arrive every 10 min.
    public var micOff: Bool { self != .listening }
}

public struct BoardMarker: Equatable, Hashable, Codable {
    /// Identifier given by the band, to send back with command 9.
    public var id: UInt32
    public var session: UInt32
    public var index: UInt32
    public init(id: UInt32, session: UInt32, index: UInt32) {
        self.id = id
        self.session = session
        self.index = index
    }

    /// Identity of the marker: the band's identifier can be reused after a reboot.
    public var key: String { "\(session)-\(index)" }
    public var date: Date { BraceletProtocol.date(session: session, index: index) }

    /// Body of `POST /bracelet/api/marker`.
    public var body: Data {
        let ms = Int64((date.timeIntervalSince1970 * 1000).rounded())
        return Data(#"{"marker_id":"\#(key)","time_ms":\#(ms)}"#.utf8)
    }
}

/// EVENTS characteristic: version u8, state u8, remaining pause u16 (s), cumulative microphone-off u32 (frames),
/// n u8, then n × { id u32, session u32, index u32 }.
public struct BoardEvents: Equatable {
    public static let maxMarkers = 8
    public var state: BoardState
    public var pauseRemaining: TimeInterval
    /// Within the band's current session.
    public var micOffFrames: Int
    public var markers: [BoardMarker]

    public init?(_ data: Data) {
        let b = [UInt8](data)
        guard b.count >= 9, b[0] == 1, let state = BoardState(rawValue: b[1]) else { return nil }
        let n = Int(b[8])
        guard n <= Self.maxMarkers, b.count == 9 + 12 * n else { return nil }
        func le(_ i: Int, _ count: Int) -> UInt32 { (0..<count).reduce(0) { $0 | UInt32(b[i + $1]) << UInt32(8 * $1) } }
        self.state = state
        pauseRemaining = TimeInterval(le(2, 2))
        micOffFrames = Int(le(4, 4))
        markers = (0..<n).map { BoardMarker(id: le(9 + 12 * $0, 4), session: le(13 + 12 * $0, 4), index: le(17 + 12 * $0, 4)) }
    }
}

/// What the screen says about a microphone turned off by the band during a requested recording.
public enum MicHold: Equatable {
    case still
    case paused(until: Date)

    /// Out of range, only the pause is still known: its end is set by the band.
    public static func current(state: BoardState?, pauseEnd: Date?, connected: Bool, now: Date) -> MicHold? {
        if connected {
            if state == .still { return .still }
            if state == .paused, let pauseEnd { return .paused(until: pauseEnd) }
            return nil
        }
        if let pauseEnd, pauseEnd > now { return .paused(until: pauseEnd) }
        return nil
    }
}

/// Markers kept on disk: `<session>-<index>.json` to send, `.sent` once confirmed by the server.
public struct MarkerStore {
    public static let sentRetention: TimeInterval = 30 * 86400
    public let directory: URL
    private let protection: FileProtectionType?

    public init(directory: URL, protection: FileProtectionType? = nil) throws {
        self.directory = directory
        self.protection = protection
        var attributes: [FileAttributeKey: Any] = [:]
        if let protection { attributes[.protectionKey] = protection }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: attributes)
        try RecordingStore.excludeFromBackup(directory)
    }

    private func url(_ marker: BoardMarker, _ type: String) -> URL {
        directory.appendingPathComponent(marker.key).appendingPathExtension(type)
    }

    /// On return the marker is on disk: the band may forget it. On error, do not acknowledge.
    /// - Parameter discard: remembered as handled, never sent (captured after a requested stop).
    /// - Returns: true if the marker was unknown.
    @discardableResult
    public func save(_ marker: BoardMarker, discard: Bool = false) throws -> Bool {
        for type in ["json", "sent"] {
            let existing = url(marker, type)
            if FileManager.default.fileExists(atPath: existing.path) {
                try Self.synchronize(existing)
                try Self.synchronize(directory)
                return false
            }
        }
        let target = url(marker, discard ? "sent" : "json")
        let temporary = url(marker, "tmp")
        var attributes: [FileAttributeKey: Any] = [:]
        if let protection { attributes[.protectionKey] = protection }
        guard FileManager.default.createFile(atPath: temporary.path, contents: try JSONEncoder().encode(marker),
                                             attributes: attributes) else { throw CocoaError(.fileWriteUnknown) }
        try Self.synchronize(temporary)
        try FileManager.default.moveItem(at: temporary, to: target)
        try Self.synchronize(directory)
        return true
    }

    /// Oldest first.
    public func pending() -> [BoardMarker] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }
            .compactMap { try? JSONDecoder().decode(BoardMarker.self, from: Data(contentsOf: $0)) }
            .sorted { ($0.session, $0.index) < ($1.session, $1.index) }
    }

    public func markSent(_ marker: BoardMarker, now: Date = Date()) throws {
        let sent = url(marker, "sent")
        try? FileManager.default.removeItem(at: sent)
        try FileManager.default.moveItem(at: url(marker, "json"), to: sent)
        try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: sent.path)
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "sent" {
            let modified = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
            if let modified, now.timeIntervalSince(modified) > Self.sentRetention {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    /// Account change: what was waiting will never be sent.
    public func discardPending() {
        for marker in pending() { try? markSent(marker) }
    }

    /// One attempt per pending marker. Only a 200 `{"ok":true}` reply releases it.
    /// - Parameter post: sends a body; nil if the server could not be reached (the rest will wait).
    public func deliver(where allowed: (BoardMarker) -> Bool = { _ in true },
                        _ post: (Data) async -> (status: Int, body: Data)?) async {
        for marker in pending() where allowed(marker) {
            guard let answer = await post(marker.body) else { return }
            let ok = (try? JSONSerialization.jsonObject(with: answer.body) as? [String: Any])?["ok"] as? Bool
            if answer.status == 200, ok == true { try? markSent(marker) }
        }
    }

    private static func synchronize(_ url: URL) throws {
        let descriptor = open(url.path, O_RDONLY)
        guard descriptor >= 0 else { throw CocoaError(.fileReadUnknown) }
        defer { close(descriptor) }
        guard fsync(descriptor) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
}

/// Microphone listening time per session: the position reached minus the microphone-off time.
/// The server keeps the maximum received: a figure that is too high cannot be corrected, hence the caution.
public struct ListeningLedger {
    /// A position is only counted after this delay: the off time that explains it has then had time to arrive.
    public static let settle: TimeInterval = 5

    public private(set) var positions: [String: Int]
    public private(set) var micOff: [String: Int]
    /// The band's current session, known for this connection only (EVENTS does not name it).
    public private(set) var boardSession: UInt32?
    private var offKnown = false
    private var recent: [(session: String, position: Int, time: TimeInterval)] = []

    public init(positions: [String: Int] = [:], micOff: [String: Int] = [:]) {
        self.positions = positions
        self.micOff = micOff
    }

    /// - Returns: true if the session changed: EVENTS must then be read again.
    public mutating func setBoardSession(_ session: UInt32) -> Bool {
        guard session != 0, session != boardSession else { return false }
        boardSession = session
        offKnown = false
        return true
    }

    /// Off time announced by EVENTS. - Returns: its increase, in frames.
    @discardableResult
    public mutating func noteMicOff(_ frames: Int) -> Int {
        guard let boardSession else { return 0 }
        offKnown = true
        let key = String(boardSession)
        let increase = max(frames - (micOff[key] ?? 0), 0)
        if increase > 0 { micOff[key] = frames }
        return increase
    }

    /// - Parameter events: the band has the EVENTS characteristic. Without it, the position is the listening time.
    public mutating func note(session: UInt32, position: Int, events: Bool, at time: TimeInterval) {
        if events, session != boardSession || !offKnown { return }
        promote(at: time)
        let key = String(session)
        // At most one reading per session per second.
        if let i = recent.lastIndex(where: { $0.session == key }), Int(recent[i].time) == Int(time) {
            recent[i] = (key, max(position, recent[i].position), time)
        } else {
            recent.append((key, position, time))
        }
    }

    /// Positions not yet counted are forgotten: their off time may never arrive.
    public mutating func connectionLost() {
        recent = []
        boardSession = nil
        offKnown = false
    }

    public mutating func listened(at time: TimeInterval) -> [String: Int] {
        promote(at: time)
        return positions.reduce(into: [:]) { $0[$1.key] = max($1.value - (micOff[$1.key] ?? 0), 0) }
    }

    public mutating func forget(where old: (String) -> Bool) {
        positions = positions.filter { !old($0.key) }
        micOff = micOff.filter { !old($0.key) }
    }

    private mutating func promote(at time: TimeInterval) {
        for sample in recent where time - sample.time >= Self.settle {
            positions[sample.session] = max(sample.position, positions[sample.session] ?? 0)
        }
        recent.removeAll { time - $0.time >= Self.settle }
    }
}
