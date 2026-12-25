import Foundation

/// Why the app is not recording. One reason at a time, the most important first (see `DowntimeObservation`).
public enum DowntimeCause: String, Codable, CaseIterable {
    /// Out of range: the band keeps recording to memory and returns the sound on reconnection.
    case disconnected
    /// iPhone Bluetooth off: same thing.
    case bluetoothOff
    /// The app was no longer running (force-quit, iPhone restarted, crash): same thing.
    case appClosed
    /// The band does not capture while charging.
    case charging
    /// The band is stopped without the user asking (board reboot, before the app's START).
    case boardOff
    /// Intended: 30-minute pause.
    case pausedByUser
    /// Intended: Stop button.
    case stoppedByUser
    /// Band memory full: it still records, the oldest sound is replaced. Not downtime.
    case memoryFull

    public var isDowntime: Bool { self != .memoryFull }
    public var isVoluntary: Bool { self == .pausedByUser || self == .stoppedByUser }
    /// The sound of these intervals exists on the band (within its memory limit): only the link was missing.
    public var bandKeepsRecording: Bool { self == .disconnected || self == .bluetoothOff || self == .appClosed }

    public var label: String {
        switch self {
        case .disconnected: return "Out of range"
        case .bluetoothOff: return "Bluetooth off"
        case .appClosed: return "App not running"
        case .charging: return "Charging"
        case .boardOff: return "Band restarted"
        case .pausedByUser: return "Paused by you"
        case .stoppedByUser: return "Stopped by you"
        case .memoryFull: return "Memory full"
        }
    }

    public var caption: String {
        switch self {
        case .disconnected, .bluetoothOff, .appClosed: return "The band kept recording; the sound arrives when it reconnects."
        case .charging: return "The band does not listen while it charges."
        case .boardOff: return "The band was off until the app told it to listen."
        case .pausedByUser, .stoppedByUser: return "Your choice."
        case .memoryFull: return "Still listening: the oldest sound is replaced."
        }
    }
}

/// What the app knows at a given moment.
public struct DowntimeObservation: Equatable {
    public enum Link: Equatable { case ready, away, bluetoothOff }
    public var link: Link = .ready
    public var userStopped = false
    public var pauseUntil: Date?
    public var charging = false
    /// The band, connected, says it is not recording.
    public var boardOff = false
    public var memoryFull = false
    public init() {}

    /// nil: recording is happening. Still (microphone off) is not downtime: it is skipped silence.
    public func cause(now: Date) -> DowntimeCause? {
        if userStopped { return .stoppedByUser }
        if let end = pauseUntil, end > now { return .pausedByUser }
        if link == .bluetoothOff { return .bluetoothOff }
        if link == .away { return .disconnected }
        if charging { return .charging }
        if boardOff { return .boardOff }
        if memoryFull { return .memoryFull }
        return nil
    }
}

public struct DowntimeEntry: Codable, Equatable {
    public var cause: DowntimeCause
    public var start: Date
    /// nil: ongoing.
    public var end: Date?
}

/// Downtime log, kept on disk, and skipped silence per day.
public struct DowntimeLog: Codable, Equatable {
    /// Below this, an interruption is not kept (a normal Bluetooth reconnection).
    public static let minimumSeconds: TimeInterval = 10
    public static let retentionDays = 45
    /// Silence from the app beyond which it counts as closed. Messages every 5 s while listening, 10 min with the microphone off.
    public static let appSilence: TimeInterval = 3 * 60
    public static let appSilenceWhenQuiet: TimeInterval = 15 * 60

    public private(set) var entries: [DowntimeEntry] = []
    public private(set) var lastBeat: Date?
    /// The last state announced infrequent messages (charging, microphone off).
    public private(set) var quiet = false
    /// Seconds of skipped silence (microphone-off included), per "yyyy-mm-dd" day.
    public private(set) var silence: [String: Double] = [:]

    public init() {}

    public var open: DowntimeEntry? { entries.last.flatMap { $0.end == nil ? $0 : nil } }

    /// One observation: opens, closes or extends the current interval.
    public mutating func observe(_ cause: DowntimeCause?, at now: Date, quiet: Bool = false) {
        lastBeat = now
        self.quiet = quiet
        if let open, open.cause == cause { return }
        closeOpen(at: now)
        if let cause { entries.append(DowntimeEntry(cause: cause, start: now, end: nil)) }
        prune(now: now)
    }

    /// At app launch: if it was silent longer than expected, the gap is "app closed".
    /// Returns the length of the gap, or nil.
    @discardableResult
    public mutating func launch(at now: Date) -> TimeInterval? {
        guard let beat = lastBeat else { lastBeat = now; return nil }
        let gap = now.timeIntervalSince(beat)
        guard gap > (quiet ? Self.appSilenceWhenQuiet : Self.appSilence) else { lastBeat = now; return nil }
        // An intended stop carries on as is; anything else is cut at the last news.
        if open?.cause == .stoppedByUser { lastBeat = now; return nil }
        closeOpen(at: beat)
        entries.append(DowntimeEntry(cause: .appClosed, start: beat, end: now))
        lastBeat = now
        return gap
    }

    /// For the app's tests: moves the last news `seconds` earlier.
    public mutating func shiftForTest(seconds: TimeInterval) { lastBeat = lastBeat.map { $0.addingTimeInterval(-seconds) } }

    public mutating func addSilence(_ seconds: Double, day: String) {
        guard seconds > 0 else { return }
        silence[day, default: 0] += seconds
    }

    private mutating func closeOpen(at time: Date) {
        guard var last = entries.last, last.end == nil else { return }
        if time.timeIntervalSince(last.start) < Self.minimumSeconds {
            entries.removeLast()
        } else {
            last.end = time
            entries[entries.count - 1] = last
        }
    }

    private mutating func prune(now: Date) {
        let limit = now.addingTimeInterval(-Double(Self.retentionDays) * 86400)
        entries.removeAll { ($0.end ?? now) < limit }
        if entries.count > 5000 { entries.removeFirst(entries.count - 5000) }
        let oldest = DowntimeTimeline.dayKey(limit, calendar: .current)
        silence = silence.filter { $0.key >= oldest }
    }
}

/// One day, split up: recorded + silence + downtime = length of the day (24 h, or from the start of the day until now).
public struct DowntimeTimeline: Equatable {
    public struct Segment: Equatable, Identifiable {
        public var cause: DowntimeCause
        public var start: Date
        public var end: Date
        public var id: Date { start }
        public var duration: TimeInterval { end.timeIntervalSince(start) }
    }

    public var day: DateInterval
    public var segments: [Segment]
    public var silenceSeconds: TimeInterval

    public static func dayKey(_ date: Date, calendar: Calendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    public static func build(_ log: DowntimeLog, dayOf date: Date, now: Date, calendar: Calendar = .current) -> DowntimeTimeline {
        let start = calendar.startOfDay(for: date)
        let fullEnd = calendar.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86400)
        let end = min(fullEnd, max(now, start))
        var segments: [Segment] = []
        for e in log.entries {
            let s = max(e.start, start), f = min(e.end ?? now, end)
            if f > s { segments.append(Segment(cause: e.cause, start: s, end: f)) }
        }
        let downtime = segments.filter { $0.cause.isDowntime }.reduce(0) { $0 + $1.duration }
        let silence = min(log.silence[dayKey(start, calendar: calendar)] ?? 0, max(end.timeIntervalSince(start) - downtime, 0))
        return DowntimeTimeline(day: DateInterval(start: start, end: end), segments: segments, silenceSeconds: silence)
    }

    public var total: TimeInterval { day.duration }
    public var downtimeSeconds: TimeInterval { segments.filter { $0.cause.isDowntime }.reduce(0) { $0 + $1.duration } }
    public func seconds(_ cause: DowntimeCause) -> TimeInterval { segments.filter { $0.cause == cause }.reduce(0) { $0 + $1.duration } }
    /// What is left: the band was listening and sending sound.
    public var recordedSeconds: TimeInterval { max(total - downtimeSeconds - silenceSeconds, 0) }
    /// Without the intended ones (pause, Stop): what there is to fix.
    public var unwantedSeconds: TimeInterval { segments.filter { $0.cause.isDowntime && !$0.cause.isVoluntary }.reduce(0) { $0 + $1.duration } }

    /// Durations by reason, longest first.
    public var byCause: [(cause: DowntimeCause, seconds: TimeInterval)] {
        DowntimeCause.allCases.map { ($0, seconds($0)) }.filter { $0.1 > 0 }.sorted { $0.1 > $1.1 }
    }

    public static func duration(_ seconds: TimeInterval) -> String {
        let m = Int((seconds / 60).rounded())
        if m < 1 { return "<1 min" }
        return m >= 60 ? (m % 60 == 0 ? "\(m / 60) h" : "\(m / 60) h \(m % 60) min") : "\(m) min"
    }
}

/// The log file, protected like the app's other data.
public enum DowntimeFile {
    public static func load(_ url: URL) -> DowntimeLog {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return (try? decoder.decode(DowntimeLog.self, from: Data(contentsOf: url))) ?? DowntimeLog()
    }

    public static func save(_ log: DowntimeLog, to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        try? encoder.encode(log).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
