import CryptoKit
import Foundation

/// A 30 to 60 s reading into the band's microphone, for the voice print of the user only.
/// Nothing here names or compares other voices.
public enum VoiceReading {
    /// Version of the text read and of the consent; sent with the consent.
    public static let textVersion = "2026-12-06"
    public static let scope = "enrol"
    public static let minimumSeconds = 30.0
    public static let maximumSeconds = 60.0
    /// Maximum backlog of the band before starting: beyond it, the reading would arrive after everything else.
    public static let backlogLimitSeconds = 10.0
    /// A request that could not leave within 7 days is abandoned.
    public static let expiryDays = 7

    public static let english = "Here is how to use wha.\n\nWear your band every day and keep your phone close. Very important: keep the app open in the background. Charge it about every three days.\n\nWhen something matters, say: memo, remind me to call Mum. Your agent gets it.\n\nIn the evening, you get a short recap of your day. Ask a question at any time, like: what did Sam say about Friday? Open the app to see the battery and your day.\n\nIf the band stops, your phone tells you why.\n\nAnd always tell people around you that you are recording."
    /// The text to read aloud.
    public static func text(language: String?) -> String { english }
}

/// The reading window, in Unix milliseconds, and the passing of time. The caller provides the time.
public struct ReadingTimer: Equatable {
    public let start: Date
    public var speed: Double
    public init(start: Date, speed: Double = 1) {
        self.start = start
        self.speed = max(speed, 0.001)
    }

    public func elapsed(at now: Date) -> TimeInterval { max(now.timeIntervalSince(start), 0) * speed }
    /// "Done" becomes active after 30 s.
    public func canFinish(at now: Date) -> Bool { elapsed(at: now) >= VoiceReading.minimumSeconds }
    /// Stops automatically at 60 s.
    public func mustStop(at now: Date) -> Bool { elapsed(at: now) >= VoiceReading.maximumSeconds }
    /// `0:23`
    public static func clock(_ seconds: TimeInterval) -> String {
        let s = Int(max(seconds, 0).rounded(.down))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// What the iPhone checks before the reading. Verdicts on the voice come from the server.
public enum VoiceReadiness: Equatable {
    case ready, notConnected, onCharger, paused
    case catchingUp(minutes: Int)
    case noisy

    /// Level (approximate dB) of the noise floor beyond which a warning is shown.
    public static let noisyAbove = 55.0

    public static func evaluate(connected: Bool, charging: Bool, paused: Bool, backlogSeconds: Double,
                                catchUpRate: Double, ambientDecibels: Double?) -> VoiceReadiness {
        if !connected { return .notConnected }
        if charging { return .onCharger }
        if paused { return .paused }
        if backlogSeconds >= VoiceReading.backlogLimitSeconds {
            let left = backlogSeconds / max(catchUpRate, 1.5)
            return .catchingUp(minutes: max(Int((left / 60).rounded(.up)), 1))
        }
        if let ambientDecibels, ambientDecibels >= noisyAbove { return .noisy }
        return .ready
    }

    public var line: String {
        switch self {
        case .ready: "Band ready"
        case .notConnected: "Band not connected"
        case .onCharger: "Take the band off the charger"
        case .paused: "Band is paused"
        case .catchingUp(let minutes): "Band is still sending earlier audio: about \(minutes) min left"
        case .noisy: "It is noisy here"
        }
    }

    /// Noise forbids nothing: "Start anyway".
    public var canStart: Bool { self == .ready || self == .noisy }
}

/// Live level during the reading (`setViewingLevel`): does the band hear the voice?
public enum VoiceLevel {
    /// Minimum gap (dB) between the level and the noise floor to say a voice is picked up.
    public static let hearingMargin = 6.0

    /// - Parameter samples: the latest readings, oldest to newest (level and floor in dBFS).
    public static func hearing(_ samples: [SoundLevel]) -> Bool {
        let recent = samples.suffix(4)
        return recent.contains { $0.level - $0.floor >= hearingMargin }
    }

    public static func ambient(_ samples: [SoundLevel]) -> Double? {
        guard let last = samples.last else { return nil }
        return last.floor + SoundLevel.approximateOffset
    }
}

/// The segments whose duration overlaps the reading window. `from` and `to` in Unix milliseconds.
public struct SegmentSpan: Equatable {
    public var name: String
    public var from: Int
    public var to: Int
    public init(name: String, from: Int, to: Int) {
        self.name = name
        self.from = from
        self.to = to
    }

    /// Oldest first.
    public static func covering(_ spans: [SegmentSpan], from: Int, to: Int) -> [String] {
        spans.filter { $0.to >= from && $0.from <= to }.sorted { $0.from < $1.from }.map(\.name)
    }
}

/// Why a reading did not give a voice print, and what the screen offers.
public enum VoiceFailure: String, Codable, Equatable, Sendable {
    case disconnected, tooShort, tooNoisy, severalVoices, music, gaps, lost, failed, off

    /// `reason` returned by `GET /voice` when `state` is `failed`.
    public init(reason: String?) {
        switch reason {
        case "too_short": self = .tooShort
        case "too_noisy": self = .tooNoisy
        case "several_voices": self = .severalVoices
        case "music": self = .music
        case "gaps": self = .gaps
        default: self = .failed
        }
    }

    public var message: String {
        switch self {
        case .disconnected: "Your band disconnected. The reading was not completed."
        case .tooShort: "Not enough speech. Read the whole text, at your normal pace."
        case .tooNoisy: "Too much noise to make a voice print. Try somewhere quieter."
        case .severalVoices: "Another voice was heard. Read again when you are alone."
        case .music: "Music was playing. Pause it and read again."
        case .gaps: "Part of the recording is missing."
        case .lost, .failed: "The reading could not be sent. Please read again."
        case .off: "Voice labels are off."
        }
    }

    public var action: String {
        switch self {
        case .disconnected: "Try again"
        case .off: "Turn on"
        default: "Read again"
        }
    }
}

/// Reply of `GET /bracelet/api/voice`.
public struct VoiceServerState: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case none, waiting, ready, failed }
    public var state: Kind
    public var reason: String?
    public var textVersion: String?
    public var enrolledAt: String?
    public var sentencesLabelled: Int?

    enum CodingKeys: String, CodingKey {
        case state, reason
        case textVersion = "text_version", enrolledAt = "enrolled_at", sentencesLabelled = "sentences_labelled"
    }

    public init(state: Kind, reason: String? = nil, textVersion: String? = nil, enrolledAt: String? = nil,
                sentencesLabelled: Int? = nil) {
        self.state = state
        self.reason = reason
        self.textVersion = textVersion
        self.enrolledAt = enrolledAt
        self.sentencesLabelled = sentencesLabelled
    }

    /// `2026-12-06T09:00:00Z` or a plain date.
    public var enrolledDate: Date? {
        guard let enrolledAt else { return nil }
        if let date = ISO8601DateFormatter().date(from: enrolledAt) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: enrolledAt) { return date }
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.dateFormat = "yyyy-MM-dd"
        return day.date(from: String(enrolledAt.prefix(10)))
    }
}

/// A route's reply: only 200 counts as confirmation. 409: consent missing. Anything else: later.
public enum VoiceCall<Value: Sendable>: Sendable {
    case ok(Value)
    case conflict
    case unreachable
}

extension VoiceCall: Equatable where Value: Equatable {}

public struct VoiceClient: Sendable {
    public static let defaultBase = ServerConfig.api
    public let base: URL
    private let session: URLSession

    public init(base: URL = VoiceClient.defaultBase, session: URLSession = URLSession(configuration: .ephemeral)) {
        self.base = base
        self.session = session
    }

    public func statusRequest(token: String) -> URLRequest { request("voice", method: "GET", token: token) }

    public func consentRequest(granted: Bool, token: String) -> URLRequest {
        json("voice/consent", token: token,
             ["scope": VoiceReading.scope, "text_version": VoiceReading.textVersion, "granted": granted])
    }

    public func enrolRequest(_ reading: VoiceRequest, token: String) -> URLRequest {
        json("voice/enrol", token: token, ["id": reading.id, "start_ms": reading.startMs, "end_ms": reading.endMs])
    }

    public func deleteRequest(token: String) -> URLRequest { json("voice/delete", token: token, [:]) }

    public func status(token: String) async -> VoiceCall<VoiceServerState> {
        await call(statusRequest(token: token)) { try? JSONDecoder().decode(VoiceServerState.self, from: $0) }
    }

    public func consent(granted: Bool, token: String) async -> VoiceCall<Bool> {
        await call(consentRequest(granted: granted, token: token)) { _ in true }
    }

    public func enrol(_ reading: VoiceRequest, token: String) async -> VoiceCall<Bool> {
        await call(enrolRequest(reading, token: token)) { _ in true }
    }

    /// 200 with `{deleted:true}`: only this reply clears the erasure owed.
    public func delete(token: String) async -> VoiceCall<Bool> {
        await call(deleteRequest(token: token)) {
            (try? JSONSerialization.jsonObject(with: $0) as? [String: Any])?["deleted"] as? Bool == true ? true : nil
        }
    }

    private func call<Value: Sendable>(_ request: URLRequest, decode: (Data) -> Value?) async -> VoiceCall<Value> {
        guard let (data, response) = try? await session.data(for: request),
              let status = (response as? HTTPURLResponse)?.statusCode else { return .unreachable }
        if status == 409 { return .conflict }
        guard status == 200 || status == 202, let value = decode(data) else { return .unreachable }
        return .ok(value)
    }

    private func json(_ path: String, token: String, _ body: [String: Any]) -> URLRequest {
        var r = request(path, method: "POST", token: token)
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return r
    }

    private func request(_ path: String, method: String, token: String) -> URLRequest {
        var r = URLRequest(url: base.appendingPathComponent(path), timeoutInterval: 30)
        r.httpMethod = method
        r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return r
    }
}

/// A reading to send: the window, the segments that contain it, what has already left.
public struct VoiceRequest: Codable, Equatable, Sendable {
    public var id: String
    public var startMs: Int
    public var endMs: Int
    public var segments: [String]
    public var uploaded: [String] = []
    public var enrolSent = false
    public var createdMs: Int

    public init(id: String = UUID().uuidString, startMs: Int, endMs: Int, segments: [String], createdMs: Int) {
        self.id = id
        self.startMs = startMs
        self.endMs = endMs
        self.segments = segments
        self.createdMs = createdMs
    }
}

/// Result of uploading one reading segment.
public enum VoiceUpload: Equatable, Sendable {
    /// The server returned the same SHA-256.
    case sent
    /// The file no longer exists.
    case missing
    /// Music was detected: the take is refused.
    case music
    /// No network or no confirmation: later.
    case later
}

/// What the server can receive. Each call answers "done" or "later".
public struct VoiceRoutes: Sendable {
    public var delete: @Sendable () async -> VoiceCall<Bool>
    public var consent: @Sendable (Bool) async -> VoiceCall<Bool>
    public var upload: @Sendable (String) async -> VoiceUpload
    public var enrol: @Sendable (VoiceRequest) async -> VoiceCall<Bool>
    public var status: @Sendable () async -> VoiceCall<VoiceServerState>

    public init(delete: @escaping @Sendable () async -> VoiceCall<Bool>,
                consent: @escaping @Sendable (Bool) async -> VoiceCall<Bool>,
                upload: @escaping @Sendable (String) async -> VoiceUpload,
                enrol: @escaping @Sendable (VoiceRequest) async -> VoiceCall<Bool>,
                status: @escaping @Sendable () async -> VoiceCall<VoiceServerState>) {
        self.delete = delete
        self.consent = consent
        self.upload = upload
        self.enrol = enrol
        self.status = status
    }

    public init(client: VoiceClient, token: String, upload: @escaping @Sendable (String) async -> VoiceUpload) {
        self.init(delete: { await client.delete(token: token) },
                  consent: { await client.consent(granted: $0, token: token) },
                  upload: upload,
                  enrol: { await client.enrol($0, token: token) },
                  status: { await client.status(token: token) })
    }
}

/// What the account has on the iPhone for voice (one folder per account).
public struct VoiceLocal: Codable, Equatable, Sendable {
    /// The user said "I agree" and has not withdrawn consent.
    public var agreed = false
    /// Consent (or withdrawal) the server has not confirmed yet: true or false = the value to send.
    public var consentOwed: Bool?
    /// Erasure requested and not yet confirmed by the server.
    public var deletionOwed = false
    public var request: VoiceRequest?
    public var failure: VoiceFailure?
    /// Last reply from the server, to show the line while offline.
    public var server: VoiceServerState?
    /// "No thanks": only used so as not to offer it again at onboarding.
    public var declined = false
    public init() {}
}

/// What the screen says about voice. Values of the "Your voice" line in Help.
public enum VoiceSummary: Equatable {
    case off, notSet, waitingToSend, sending, checking, on(since: Date?), deleting

    public var line: String {
        switch self {
        case .off: "Off"
        case .notSet: "Not set"
        case .waitingToSend: "Waiting to send"
        case .sending: "Sending"
        case .checking: "Checking"
        case .on: "On"
        case .deleting: "Deleting"
        }
    }
}

public struct VoiceFolder {
    public let directory: URL
    private let protection: FileProtectionType?

    public init(directory: URL, protection: FileProtectionType? = nil) {
        self.directory = directory
        self.protection = protection
    }

    /// One folder per account: a reading never goes to an account other than its own.
    public static func name(owner: String) -> String {
        owner.isEmpty ? "phone" : SHA256.hash(data: Data(owner.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    private var stateFile: URL { directory.appendingPathComponent("voice.json") }

    public var local: VoiceLocal {
        (try? Data(contentsOf: stateFile)).flatMap { try? JSONDecoder().decode(VoiceLocal.self, from: $0) } ?? VoiceLocal()
    }

    public func update(_ change: (inout VoiceLocal) -> Void) {
        var value = local
        change(&value)
        store(value)
    }

    public func removeAll() { try? FileManager.default.removeItem(at: directory) }

    // MARK: - What the user wants

    /// "I agree": the consent leaves with the reading, or as soon as possible.
    public func agree() {
        update { $0.agreed = true; $0.consentOwed = true; $0.declined = false; $0.failure = nil }
    }

    /// "No thanks": nothing is computed, nothing is sent.
    public func decline() {
        update { if !$0.agreed { $0.declined = true } }
    }

    /// "Turn off": consent is withdrawn on the server (and the work in progress abandoned).
    public func withdraw() {
        update { $0.agreed = false; $0.consentOwed = false; $0.request = nil; $0.failure = nil }
    }

    /// "Delete my voice print": everything goes; the erasure stays owed until the server confirms it.
    public func requestDeletion() {
        update {
            $0.agreed = false; $0.consentOwed = nil; $0.deletionOwed = true; $0.request = nil; $0.failure = nil
            $0.server = nil
        }
    }

    public func begin(_ request: VoiceRequest) {
        update { $0.request = request; $0.failure = nil }
    }

    public func cancelReading() {
        update { $0.request = nil }
    }

    public func fail(_ failure: VoiceFailure) {
        update { $0.request = nil; $0.failure = failure }
    }

    /// Sign-out: a reading that has not left will not leave under another account. An owed erasure stays.
    public func discardReading() {
        if local.deletionOwed { requestDeletion() } else { update { $0.request = nil; $0.failure = nil } }
    }

    // MARK: - Reading the state

    public func summary(online: Bool = true) -> VoiceSummary {
        let value = local
        if value.deletionOwed { return .deleting }
        if let request = value.request {
            if !request.enrolSent { return online ? .sending : .waitingToSend }
            return .checking
        }
        if value.server?.state == .ready { return .on(since: value.server?.enrolledDate) }
        if value.agreed { return .notSet }
        return .off
    }

    /// Page text while a request is waiting, otherwise nil.
    public var waitingText: String? {
        local.request != nil && local.request?.enrolSent == false ? "Waiting for your server" : nil
    }

    // MARK: - Sending

    /// One pass, in order: owed erasure, owed consent, segments (oldest first), enrolment, state.
    /// Stops at the first "later". No route is called without consent.
    public func sync(_ routes: VoiceRoutes, now: Date = Date(), discover: Bool = false) async {
        var value = local
        if value.deletionOwed {
            guard case .ok = await routes.delete() else { return }
            update { $0.deletionOwed = false; $0.server = nil }
            value = local
        }
        if let owed = value.consentOwed {
            switch await routes.consent(owed) {
            case .ok: update { if $0.consentOwed == owed { $0.consentOwed = nil } }
            default: return
            }
            value = local
        }
        guard var request = value.request else {
            // A print may exist without this phone knowing it (made on the server, or on another phone): then it is on.
            if value.agreed || discover, case .ok(let state) = await routes.status() {
                update { $0.server = state; if state.state == .ready { $0.agreed = true } }
            }
            return
        }
        guard value.agreed else { cancelReading(); return }
        let age = now.timeIntervalSince1970 - Double(request.createdMs) / 1000
        if age > Double(VoiceReading.expiryDays) * 86400 { return fail(.lost) }
        if !request.enrolSent {
            for name in request.segments where !request.uploaded.contains(name) {
                switch await routes.upload(name) {
                case .sent:
                    request.uploaded.append(name)
                    keep(request)
                case .missing: return fail(.lost)
                case .music: return fail(.music)
                case .later: return
                }
            }
            switch await routes.enrol(request) {
            case .ok:
                request.enrolSent = true
                keep(request)
            case .conflict:
                update { $0.agreed = false; $0.request = nil; $0.failure = .off }
                return
            case .unreachable: return
            }
        }
        guard case .ok(let state) = await routes.status() else { return }
        switch state.state {
        case .ready:
            // During "Read again" the old print stays active: only a print made after the reading counts.
            let fresh = state.enrolledAt.map { !$0.contains("T") || (state.enrolledDate.map { $0.timeIntervalSince1970 * 1000 >= Double(request.endMs) - 1000 } ?? true) } ?? true
            guard fresh else { return update { $0.server = state } }
            update { if $0.request?.id == request.id { $0.request = nil; $0.failure = nil }; $0.server = state }
        case .failed:
            update { if $0.request?.id == request.id { $0.request = nil; $0.failure = VoiceFailure(reason: state.reason) } }
        case .none, .waiting:
            update { $0.server = $0.server?.state == .ready ? $0.server : state }
        }
    }

    private func keep(_ request: VoiceRequest) {
        update { if $0.request?.id == request.id { $0.request = request } }
    }

    private func store(_ value: VoiceLocal) {
        guard (try? prepare()) != nil, let data = try? JSONEncoder().encode(value) else { return }
        try? data.write(to: stateFile, options: .atomic)
        if let protection { try? FileManager.default.setAttributes([.protectionKey: protection], ofItemAtPath: stateFile.path) }
    }

    private func prepare() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }
}
