import Foundation

/// Music on a speaker: the band's sound captured during that time is deleted on the iPhone and is never
/// sent. Deletion is permanent: at the slightest doubt, the sound is kept.

/// Interval in Unix milliseconds, end excluded.
public struct MsInterval: Equatable, Codable {
    public var start: Int
    public var end: Int
    public init(_ start: Int, _ end: Int) { self.start = start; self.end = end }
}

public enum AudioOutput: String, Codable {
    case headphones, phoneSpeaker, externalSpeaker, unknown

    public enum Mark: String, Codable { case speaker, headphones }

    /// `portType`: raw value of `AVAudioSession.Port`. `marks`: exceptions chosen by the user.
    /// Intended rule: anything that is neither the iPhone itself nor AirPods is a speaker.
    /// `verdicts`: the server's classification (normalised keys); a user's choice takes precedence.
    public static func classify(portType: String, name: String, marks: [String: Mark] = [:],
                                verdicts: [String: Mark] = [:]) -> AudioOutput {
        switch portType {
        case "": return .unknown
        case "Speaker", "Receiver": return .phoneSpeaker
        default:
            if let chosen = marks[name] { return chosen == .headphones ? .headphones : .externalSpeaker }
            if name.lowercased().contains("airpods") || verdicts[OutputNames.key(name)] == .headphones { return .headphones }
            return .externalSpeaker
        }
    }

    public static func isBluetooth(portType: String) -> Bool { portType.hasPrefix("Bluetooth") }

    /// Several outputs: "speaker" only if they all are.
    public static func combined(_ outputs: [AudioOutput]) -> AudioOutput {
        if outputs.contains(.headphones) { return .headphones }
        guard let first = outputs.first, outputs.allSatisfy({ $0 == first }) else { return .unknown }
        return first
    }
}

/// History of the audio output, as periods during which successive readings agree.
public struct RouteLog: Equatable, Codable {
    public struct Run: Equatable, Codable {
        public var from: Int
        public var to: Int
        public var output: AudioOutput
        public var name: String? = nil
    }
    /// Beyond this gap between two readings, nothing is claimed about what happened in between.
    public static let maxGapMs = 30_000
    public static let keepMs = 14 * 86_400_000
    public private(set) var runs: [Run] = []
    public init() {}

    public mutating func record(_ output: AudioOutput, name: String? = nil, at ms: Int) {
        if let last = runs.last, last.output == output, last.name == name, ms >= last.to, ms - last.to <= Self.maxGapMs {
            runs[runs.count - 1].to = ms
        } else {
            runs.append(Run(from: ms, to: ms, output: output, name: name))
        }
        runs.removeAll { $0.to < ms - Self.keepMs }
    }

    public var externalSpeaker: [MsInterval] {
        runs.filter { $0.output == .externalSpeaker && $0.to > $0.from }.map { MsInterval($0.from, $0.to) }
    }
}

/// The iPhone's own rule, without Spotify or server: another app is playing sound and the output is not
/// headphones or earphones.
public enum PhoneAudio {
    public struct Port: Equatable {
        public var type: String
        public var name: String
        public init(type: String, name: String) { self.type = type; self.name = name }
    }

    static func isHeadphones(_ port: Port, marks: [String: AudioOutput.Mark], verdicts: [String: AudioOutput.Mark] = [:]) -> Bool {
        if AudioOutput.classify(portType: port.type, name: port.name, marks: marks, verdicts: verdicts) == .headphones { return true }
        // The headphone jack, unless the user said it is a speaker.
        return port.type == "Headphones" && marks[port.name] != .speaker
    }

    /// `otherAudio`: `AVAudioSession.isOtherAudioPlaying`, which does not count this app's sounds.
    /// An unknown output counts as a speaker.
    public static func discards(otherAudio: Bool, outputs: [Port], marks: [String: AudioOutput.Mark] = [:],
                                verdicts: [String: AudioOutput.Mark] = [:]) -> Bool {
        otherAudio && !outputs.contains { isHeadphones($0, marks: marks, verdicts: verdicts) }
    }
}

/// The periods during which this rule held at every reading.
public struct PhoneAudioLog: Equatable, Codable {
    public struct Run: Equatable, Codable {
        public var from: Int
        public var to: Int
        public var names: [String]
    }
    public private(set) var runs: [Run] = []
    /// The last reading met the rule: the current period has no end yet.
    private var open = false
    public init() {}

    public mutating func record(discarding: Bool, output: String, at ms: Int) {
        if !discarding {
            open = false
        } else if open, let last = runs.last, ms >= last.to, ms - last.to <= RouteLog.maxGapMs {
            // Beyond this gap, nothing is claimed between two readings: another period starts.
            runs[runs.count - 1].to = ms
            if !last.names.contains(output) { runs[runs.count - 1].names.append(output) }
        } else {
            runs.append(Run(from: ms, to: ms, names: [output]))
            open = true
        }
        runs.removeAll { $0.to < ms - RouteLog.keepMs }
    }

    /// The moments to delete, shortened by one second at each known edge. The current period has no
    /// end edge: it runs until the last reading.
    public var intervals: [MsInterval] {
        runs.enumerated().compactMap { index, run in
            let ongoing = open && index == runs.count - 1
            let value = MsInterval(run.from + MusicCut.marginMs, run.to - (ongoing ? 0 : MusicCut.marginMs))
            return value.end > value.start ? value : nil
        }
    }

    public func cause(from: Int, to: Int) -> String {
        let names = runs.filter { $0.to > from && $0.from < to }.flatMap(\.names).filter { !$0.isEmpty }
        return "Audio playing on iPhone: " + (names.isEmpty ? "unknown output" : Set(names).sorted().joined(separator: ", "))
    }
}

/// What the server knows from Spotify: `GET /bracelet/api/music?from=…&to=…`.
public struct MusicReport: Equatable, Decodable {
    public struct Span: Equatable, Decodable {
        public var start_ms: Int
        public var end_ms: Int
        public var device_type: String?
        public init(start_ms: Int, end_ms: Int, device_type: String?) {
            self.start_ms = start_ms; self.end_ms = end_ms; self.device_type = device_type
        }
    }
    /// Time of the last Spotify reading.
    public var seen_ms: Int?
    public var spans: [Span]
    public init(seen_ms: Int?, spans: [Span]) { self.seen_ms = seen_ms; self.spans = spans }
}

/// Trace of deletions: when, how much, on which output. No sound and no text.
public struct RemovalLog: Equatable, Codable {
    public struct Entry: Equatable, Codable, Identifiable {
        public var atMs: Int
        public var seconds: Double
        public var cause: String
        public var id: Int { atMs }
    }
    public static let limit = 500
    /// Newest to oldest.
    public private(set) var entries: [Entry] = []
    public private(set) var totalSeconds = 0.0
    public init() {}

    public mutating func record(atMs: Int, seconds: Double, cause: String) {
        // Two deletions in the same file: each line keeps its identity.
        var atMs = atMs
        while entries.contains(where: { $0.atMs == atMs }) { atMs += 1 }
        entries.insert(Entry(atMs: atMs, seconds: seconds, cause: cause), at: 0)
        entries.sort { $0.atMs > $1.atMs }
        if entries.count > Self.limit { entries.removeLast(entries.count - Self.limit) }
        totalSeconds += seconds
    }
}

public enum MusicCut {
    /// Any Spotify device other than a phone is a speaker by itself (AirPods are already excluded by
    /// the server). For the phone, its audio output decides. Unknown type: kept.
    static func isSpeakerDevice(_ type: String?) -> Bool {
        let type = (type ?? "").lowercased()
        return !type.isEmpty && type != "smartphone"
    }
    public static let marginMs = 1000
    static let joinMs = 1500

    /// The conditions at the present instant. Sound is only deleted if all three are met.
    public struct Conditions: Equatable {
        public var filterOn: Bool
        /// `nil`: the server has no recent Spotify reading.
        public var playing: Bool?
        /// Device type announced by Spotify, during playback.
        public var device: String?
        public var onSpeaker: Bool
        public var deletes: Bool { filterOn && playing == true && onSpeaker }
    }

    static let freshMs = 20_000

    /// `phoneAudio`: the iPhone says another app is playing sound. It knows at once: if Spotify was on the
    /// phone and that is no longer the case, playback is over even before the server's next reading.
    public static func conditions(_ report: MusicReport?, filterOn: Bool, output: AudioOutput, now: Int,
                                  phoneAudio: Bool = true) -> Conditions {
        guard let report, let seen = report.seen_ms, now - seen <= freshMs else {
            return Conditions(filterOn: filterOn, playing: nil, device: nil, onSpeaker: false)
        }
        guard let span = report.spans.filter({ $0.end_ms >= seen - 1000 }).max(by: { $0.end_ms < $1.end_ms }) else {
            return Conditions(filterOn: filterOn, playing: false, device: nil, onSpeaker: false)
        }
        let type = (span.device_type ?? "").lowercased()
        if type == "smartphone" && !phoneAudio {
            return Conditions(filterOn: filterOn, playing: false, device: nil, onSpeaker: false)
        }
        let speaker = isSpeakerDevice(type) || (type == "smartphone" && output == .externalSpeaker)
        return Conditions(filterOn: filterOn, playing: true, device: span.device_type, onSpeaker: speaker)
    }

    /// Why this sound was deleted, in displayable words.
    public static func cause(_ report: MusicReport, route: RouteLog, from: Int, to: Int) -> String {
        let spans = report.spans.filter { $0.end_ms > from && $0.start_ms < to }
        if let type = spans.compactMap(\.device_type).first(where: { isSpeakerDevice($0) }) {
            return "Spotify device: \(type)"
        }
        let names = route.runs.filter { $0.output == .externalSpeaker && $0.to > from && $0.from < to }.compactMap(\.name)
        return "iPhone output: \(Set(names).sorted().joined(separator: ", "))"
    }

    /// The moments to delete: confirmed music AND output on a speaker. Each period is shortened by
    /// one second at each edge, so as not to cut speech at the start or end of a pause.
    public static func intervals(_ report: MusicReport, phoneOnSpeaker: [MsInterval]) -> [MsInterval] {
        var found: [MsInterval] = []
        for span in report.spans where span.end_ms > span.start_ms {
            let type = (span.device_type ?? "").lowercased()
            if isSpeakerDevice(type) {
                found.append(MsInterval(span.start_ms, span.end_ms))
            } else if type == "smartphone" {
                for route in phoneOnSpeaker {
                    let a = max(span.start_ms, route.start), b = min(span.end_ms, route.end)
                    if b > a { found.append(MsInterval(a, b)) }
                }
            }
        }
        var merged: [MsInterval] = []
        for i in found.sorted(by: { $0.start < $1.start }) {
            if let last = merged.last, i.start - last.end <= joinMs {
                merged[merged.count - 1].end = max(last.end, i.end)
            } else {
                merged.append(i)
            }
        }
        return merged.map { MsInterval($0.start + marginMs, $0.end - marginMs) }.filter { $0.end > $0.start }
    }
}

public enum SegmentTrim {
    public struct Result: Equatable {
        /// Complete `.bseg` files, each with its own start time.
        public var parts: [(start: Date, data: Data)]
        public var removedFrames: Int
        public static func == (a: Result, b: Result) -> Bool {
            a.removedFrames == b.removedFrames && a.parts.map(\.data) == b.parts.map(\.data)
        }
    }

    /// `nil`: no frame concerned, the file stays as it is.
    public static func cut(_ data: Data, removing cuts: [MsInterval]) throws -> Result? {
        let b = [UInt8](data)
        guard b.count >= 16, Array(b[0..<4]) == Array("BRAS".utf8), b[4] == 1 else { throw SegmentError.badHeader }
        func le(_ at: Int, _ n: Int) -> UInt64 { (0..<n).reduce(0) { $0 | UInt64(b[at + $1]) << (8 * $1) } }
        let origin = Int(le(8, 8))
        var parts: [(start: Date, data: Data)] = []
        var current = Data(), currentStart = 0, removed = 0, i = 16
        func close() {
            if !current.isEmpty {
                var file = Data(b[0..<8])
                file.appendLE(UInt64(currentStart))
                file.append(current)
                parts.append((Date(timeIntervalSince1970: Double(currentStart) / 1000), file))
            }
            current = Data()
        }
        while i + 7 <= b.count {
            let length = Int(le(i + 1, 2))
            let end = i + 7 + length
            guard end <= b.count else { break }  // truncated end
            let time = origin + Int(le(i + 3, 4))
            let isFrame = b[i] == SegmentRecordType.opusFrame.rawValue
            if cuts.contains(where: { time >= $0.start && time < $0.end }) {
                if isFrame { removed += 1; close() }
            } else if isFrame || !current.isEmpty || b[i] == SegmentRecordType.sequenceGap.rawValue {
                // A reconnection mark only applies to the very beginning of the original file.
                if isFrame && current.isEmpty { currentStart = time }
                if isFrame || !current.isEmpty {
                    current.append(b[i])
                    current.appendLE(UInt16(length))
                    current.appendLE(UInt32(clamping: time - currentStart))
                    current.append(contentsOf: b[(i + 7)..<end])
                }
            }
            i = end
        }
        close()
        return removed == 0 ? nil : Result(parts: parts, removedFrames: removed)
    }

    /// Replaces a segment with its kept parts (none: it disappears). The parts are first written under a
    /// temporary name, which the upload ignores; the original is only deleted once they are all in place.
    @discardableResult
    /// - Parameter checked: false if the parts still have to go through another check.
    public static func replace(_ url: URL, with result: Result, protection: FileProtectionType? = nil,
                               checked: Bool = true) throws -> [URL] {
        let directory = url.deletingLastPathComponent()
        var attributes: [FileAttributeKey: Any] = [:]
        if let protection { attributes[.protectionKey] = protection }
        var written: [URL] = []
        for part in result.parts {
            let base = "rec_" + SegmentWriter.stamp(part.start)
            var target = directory.appendingPathComponent(base).appendingPathExtension(SegmentWriter.fileExtension)
            var n = 1
            while FileManager.default.fileExists(atPath: target.path) {
                target = directory.appendingPathComponent("\(base)_\(n)").appendingPathExtension(SegmentWriter.fileExtension)
                n += 1
            }
            let temporary = target.appendingPathExtension("tmp")
            try? FileManager.default.removeItem(at: temporary)
            guard FileManager.default.createFile(atPath: temporary.path, contents: part.data, attributes: attributes) else {
                throw CocoaError(.fileWriteUnknown)
            }
            // Marked before appearing: a kept part is not examined again.
            if checked { MusicMarker.markChecked(target, protection: protection) }
            else { try? FileManager.default.removeItem(at: MusicMarker.url(for: target)) }
            try FileManager.default.moveItem(at: temporary, to: target)
            written.append(target)
        }
        try FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: MusicMarker.url(for: url))
        return written
    }
}

/// A segment that already went through the music filter.
public enum MusicMarker {
    public static func url(for segment: URL) -> URL { segment.appendingPathExtension("checked") }
    public static func isChecked(_ segment: URL) -> Bool {
        FileManager.default.fileExists(atPath: url(for: segment).path)
    }
    public static func markChecked(_ segment: URL, protection: FileProtectionType? = nil) {
        var attributes: [FileAttributeKey: Any] = [:]
        if let protection { attributes[.protectionKey] = protection }
        FileManager.default.createFile(atPath: url(for: segment).path, contents: Data(), attributes: attributes)
    }
}
