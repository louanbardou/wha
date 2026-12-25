import AVFoundation
import BraceletCore
import Foundation

/// Music: the sound captured during that time is deleted here, before any upload. Two rules combined: another app
/// is playing sound on the iPhone outside headphones (seen by the iPhone alone), or Spotify is playing on a
/// speaker (seen by the server). The audio output is read at every wake-up by the band.
@MainActor
final class MusicFilter: ObservableObject {
    enum Decision {
        /// Upload this file.
        case send
        /// No sure answer yet: later.
        case wait
        /// Server unreachable: no point trying the next ones.
        case offline
        /// Part of it was deleted; the file was replaced by what is left (maybe nothing).
        case removed
    }

    struct Output: Equatable {
        var name: String
        var kind: AudioOutput
    }

    private enum Keys {
        static let enabled = "musicFilter.enabled"
        static let since = "musicFilter.since"
        static let marks = "musicFilter.marks"
        static let verdicts = "musicFilter.verdicts"
        static let sentOutputs = "musicFilter.sentOutputs"
        static let verdictsAt = "musicFilter.verdictsAt"
        static let devices = "musicFilter.devices"
    }

    private static let url = ServerConfig.api.absoluteString + "/music"
    /// Beyond this delay after the end of the file, the Spotify reading is no longer awaited: only what is confirmed is deleted.
    private static let waitMs = 180_000

    @Published var enabled: Bool {
        didSet {
            defaults.set(enabled, forKey: Keys.enabled)
            // What was recorded with the filter off is never deleted afterwards.
            if enabled && !oldValue { defaults.set(Self.now, forKey: Keys.since) }
        }
    }
    @Published private(set) var current = Output(name: "", kind: .unknown)
    @Published private(set) var bluetoothDevices: [String]
    @Published private(set) var marks: [String: AudioOutput.Mark]
    @Published private(set) var removals = RemovalLog()
    /// The server's classification (speaker or headphones by output name), kept on the iPhone.
    private var verdicts: [String: AudioOutput.Mark] = [:]
    private var sentOutputs: Set<String> = []
    private var outputTask: Task<Void, Never>?
    /// The conditions right now, kept up to date while a screen is looking at them (`watch`).
    @Published private(set) var live: MusicCut.Conditions?
    /// At the last reading, another app was playing sound outside headphones: the name of the output.
    @Published private(set) var phonePlaying: String?

    private let defaults = UserDefaults.standard
    private var key: String { JournalAuth.token(.read) }
    private var route = RouteLog()
    private var phone = PhoneAudioLog()
    private var lastSample = -TimeInterval.infinity
    private var lastCheck = -TimeInterval.infinity
    private var wasPhonePlaying = false
    private var observer: NSObjectProtocol?

    private static var now: Int { Int(Date().timeIntervalSince1970 * 1000) }

    init() {
        let defaults = UserDefaults.standard
        enabled = defaults.object(forKey: Keys.enabled) as? Bool ?? true
        if defaults.object(forKey: Keys.since) == nil { defaults.set(Self.now, forKey: Keys.since) }
        bluetoothDevices = defaults.stringArray(forKey: Keys.devices) ?? []
        marks = (defaults.dictionary(forKey: Keys.marks) as? [String: String] ?? [:])
            .compactMapValues(AudioOutput.Mark.init(rawValue:))
        verdicts = (defaults.dictionary(forKey: Keys.verdicts) as? [String: String] ?? [:])
            .compactMapValues(AudioOutput.Mark.init(rawValue:))
        sentOutputs = Set(defaults.stringArray(forKey: Keys.sentOutputs) ?? [])
        route = Self.load("route.json") ?? RouteLog()
        phone = Self.load("phone.json") ?? PhoneAudioLog()
        removals = Self.load("removals.json") ?? RemovalLog()
        observer = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil,
                                                          queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sample(force: true) }
        }
        sample(force: true)
    }

    // MARK: - Classification of the outputs by the server

    private static let outputsURL = ServerConfig.api.appendingPathComponent("outputs")

    private func outputsRequest(_ method: String, body: Data? = nil) -> URLRequest? {
        guard !key.isEmpty else { return nil }
        var request = URLRequest(url: Self.outputsURL, timeoutInterval: 20)
        request.httpMethod = method
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        if let body { request.httpBody = body; request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        return request
    }

    /// Unknown names are sent once; offline or refused, they are sent again at the next output change.
    private func shareOutputs(_ ports: [(type: String, name: String)]) {
        let marked = Set(marks.keys.map(OutputNames.key))
        let list = OutputNames.unknown(ports, verdicts: verdicts, marked: marked, sent: sentOutputs)
        guard !list.isEmpty, outputTask == nil, let body = try? JSONSerialization.data(withJSONObject: ["outputs": list]),
              let request = outputsRequest("PUT", body: body) else { return }
        let names = list.compactMap { $0["name"] }.map(OutputNames.key)
        outputTask = Task { [weak self] in
            let status = (try? await URLSession(configuration: .ephemeral).data(for: request).1 as? HTTPURLResponse)?.statusCode
            guard let self else { return }
            if let status, (200..<300).contains(status) {
                self.sentOutputs.formUnion(names)
                self.defaults.set(Array(self.sentOutputs), forKey: Keys.sentOutputs)
            }
            self.outputTask = nil
        }
    }

    /// At launch, then at most once an hour.
    func refreshVerdicts() async {
        let last = defaults.double(forKey: Keys.verdictsAt)
        guard Date().timeIntervalSince1970 - last >= 3600, let request = outputsRequest("GET"),
              let (data, response) = try? await URLSession(configuration: .ephemeral).data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200, let fresh = OutputNames.verdicts(from: data) else { return }
        verdicts = fresh
        defaults.set(fresh.mapValues(\.rawValue), forKey: Keys.verdicts)
        defaults.set(Date().timeIntervalSince1970, forKey: Keys.verdictsAt)
        sample(force: true)
    }

    func mark(_ device: String, _ value: AudioOutput.Mark?) {
        marks[device] = value
        defaults.set(marks.mapValues(\.rawValue), forKey: Keys.marks)
        sample(force: true)
    }

    // MARK: - Audio output

    private static func portType(_ port: AVAudioSession.Port) -> String {
        switch port {
        case .builtInSpeaker: return "Speaker"
        case .builtInReceiver: return "Receiver"
        case .headphones: return "Headphones"
        case .airPlay: return "AirPlay"
        case .carAudio: return "CarAudio"
        case .HDMI: return "HDMIOutput"
        case .bluetoothA2DP: return "BluetoothA2DPOutput"
        case .bluetoothLE: return "BluetoothLE"
        case .bluetoothHFP: return "BluetoothHFP"
        default: return port.rawValue
        }
    }

    /// At most one reading every 5 s, except for a change signalled by iOS or the start and end of another app's sound.
    func sample(force: Bool = false) {
        let uptime = ProcessInfo.processInfo.systemUptime
        guard force || uptime - lastCheck >= 0.5 else { return }
        lastCheck = uptime
        let session = AVAudioSession.sharedInstance()
        // This app's sounds (playback) do not count.
        let otherAudio = session.isOtherAudioPlaying
        guard force || otherAudio != wasPhonePlaying || uptime - lastSample >= 5 else { return }
        wasPhonePlaying = otherAudio
        lastSample = uptime
        let outputs = session.currentRoute.outputs
        for output in outputs {
            let name = output.portName
            if AudioOutput.isBluetooth(portType: Self.portType(output.portType)), !bluetoothDevices.contains(name) {
                bluetoothDevices.append(name)
                defaults.set(bluetoothDevices, forKey: Keys.devices)
            }
        }
        let kind = AudioOutput.combined(outputs.map {
            AudioOutput.classify(portType: Self.portType($0.portType), name: $0.portName, marks: marks, verdicts: verdicts)
        })
        let value = Output(name: outputs.map(\.portName).joined(separator: ", "), kind: kind)
        if value != current { current = value }
        route.record(kind, name: value.name, at: Self.now)
        Self.save(route, "route.json")
        let discarding = PhoneAudio.discards(otherAudio: otherAudio, outputs: outputs.map {
            PhoneAudio.Port(type: Self.portType($0.portType), name: $0.portName)
        }, marks: marks, verdicts: verdicts)
        shareOutputs(outputs.map { (Self.portType($0.portType), $0.portName) })
        let name = kind == .phoneSpeaker ? "iPhone speaker" : value.name
        phone.record(discarding: discarding, output: name, at: Self.now)
        Self.save(phone, "phone.json")
        let playing = discarding ? (name.isEmpty ? "unknown output" : name) : nil
        if playing != phonePlaying { phonePlaying = playing }
    }

    // MARK: - Live

    /// The sound captured right now will be deleted.
    var deletingNow: Bool {
        #if DEBUG
        if DebugOptions.has("-speakerMusic") { return true }
        #endif
        return enabled && (phonePlaying != nil || live?.deletes == true)
    }

    /// Keeps `live` up to date until the task is cancelled: the server every second, and what the iPhone knows
    /// by itself (is another app playing sound?) twice a second.
    func watch() async {
        live = nil  // an old state is never shown as current
        var report: MusicReport?
        var asked = -TimeInterval.infinity
        var wasPlaying = false
        while !Task.isCancelled {
            let playing = AVAudioSession.sharedInstance().isOtherAudioPlaying
            let uptime = ProcessInfo.processInfo.systemUptime
            // A sound starting or ending on the iPhone: ask again right away.
            if uptime - asked >= 1 || playing != wasPlaying {
                asked = uptime
                report = await spotifyNow()
                if Task.isCancelled { break }
            }
            wasPlaying = playing
            sample()
            let found = MusicCut.conditions(report, filterOn: enabled, output: current.kind, now: Self.now,
                                            phoneAudio: AVAudioSession.sharedInstance().isOtherAudioPlaying)
            if found != live { live = found }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    private func spotifyNow() async -> MusicReport? {
        let now = Self.now
        guard !key.isEmpty, case let (body?, 200) = await fetch(from: now - 60_000, to: now + 1000) else { return nil }
        return try? JSONDecoder().decode(MusicReport.self, from: body)
    }

    /// (body, HTTP code); zero code if the server is unreachable.
    private func fetch(from: Int, to: Int) async -> (Data?, Int) {
        guard let url = URL(string: "\(Self.url)?from=\(from)&to=\(to)") else { return (nil, 0) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        guard let (body, response) = try? await URLSession.shared.data(for: request),
              let status = (response as? HTTPURLResponse)?.statusCode else { return (nil, 0) }
        return (body, status)
    }

    // MARK: - Before uploading

    func check(_ segment: URL) async -> Decision {
        guard enabled, !MusicMarker.isChecked(segment) else { return .send }
        guard let data = try? Data(contentsOf: segment), let contents = try? SegmentReader.parse(data) else { return .send }
        let start = Int(contents.startDate.timeIntervalSince1970 * 1000)
        guard start >= defaults.integer(forKey: Keys.since) else { return .send }
        let end = start + Int(contents.lastOffsetMs) + 20
        let keep = {
            MusicMarker.markChecked(segment, protection: RecordingStore.protection)
            return Decision.send
        }
        sample()
        // The iPhone's rule first: it waits for neither server nor key. The kept parts then go through
        // the Spotify check.
        switch remove(phone.intervals, from: segment, data: data, start: start,
                      cause: phone.cause(from: start, to: end), checked: false) {
        case .removed: return .removed
        case .wait: return .wait
        default: break
        }
        guard !key.isEmpty else { return keep() }
        let (body, status) = await fetch(from: start, to: min(end, start + 7_200_000))
        guard status != 0 else { return .offline }
        guard status == 200, let body, let report = try? JSONDecoder().decode(MusicReport.self, from: body) else {
            // The filter must not block the upload indefinitely: when in doubt, keep.
            return status == 404 || Self.now - end > 3_600_000 ? keep() : .wait
        }
        if (report.seen_ms ?? 0) < end && Self.now - end < Self.waitMs { return .wait }
        sample()
        let cuts = MusicCut.intervals(report, phoneOnSpeaker: route.externalSpeaker)
        // The filter may have been switched off during the request.
        guard enabled else { return .wait }
        let decision = remove(cuts, from: segment, data: data, start: start,
                              cause: MusicCut.cause(report, route: route, from: start, to: end), checked: true)
        return decision == .send ? keep() : decision
    }

    /// `.send`: nothing to remove from this file.
    private func remove(_ cuts: [MsInterval], from segment: URL, data: Data, start: Int, cause: String,
                        checked: Bool) -> Decision {
        guard !cuts.isEmpty else { return .send }
        // The file may have disappeared in the meantime.
        guard FileManager.default.fileExists(atPath: segment.path) else { return .wait }
        do {
            guard let result = try SegmentTrim.cut(data, removing: cuts) else { return .send }
            for part in try SegmentTrim.replace(segment, with: result, protection: RecordingStore.protection, checked: checked) {
                try? RecordingStore.excludeFromBackup(part)
            }
            removals.record(atMs: start, seconds: Double(result.removedFrames) * BraceletProtocol.frameDurationSeconds,
                            cause: cause)
            Self.save(removals, "removals.json")
            return .removed
        } catch {
            NSLog("wha music filter: %@", String(describing: error))
            return .wait
        }
    }

    // MARK: - Files

    private static func file(_ name: String) -> URL? {
        guard let folder = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                        appropriateFor: nil, create: true) else { return nil }
        return folder.appendingPathComponent("music-" + name)
    }

    private static func load<T: Decodable>(_ name: String) -> T? {
        guard let url = file(name), let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private static func save<T: Encodable>(_ value: T, _ name: String) {
        guard let url = file(name), let data = try? JSONEncoder().encode(value) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
