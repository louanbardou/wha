import CoreBluetooth
import BraceletCore
import SwiftUI
import UIKit

/// `stopped`: no band. As soon as a band is paired, it records.
enum RecordingIntent: String {
    case stopped, recording, paused
}

enum LinkState: Equatable {
    case bluetoothUnavailable(String)
    case idle
    case scanning
    case connecting
    case discovering
    case ready
    case incompatible(String)
}

struct DiscoveredBracelet: Identifiable {
    let peripheral: CBPeripheral
    var name: String
    var rssi: Int?
    var id: UUID { peripheral.identifier }
}

struct SoundSample: Identifiable {
    let id = UUID()
    let time: Date
    let sound: SoundLevel
    let open: Bool
}

/// Everything runs on the main thread (CBCentralManager created with `queue: .main`).
@MainActor
final class BraceletManager: NSObject, ObservableObject {
    private enum Keys {
        static let device = "braceletIdentifier"
        static let intent = "recordingIntent"
        /// Set only by the app's Stop button; recording is wanted as long as it is not set.
        static let userStopped = "recordingStoppedByUser"
        static let retention = "retentionDays"
        static let segment = "segmentMinutes"
        static let skipSilence = "skipSilence"
        static let margin = "gateMarginDecibels3"
        static let minimum = "gateMinimumTenths"
        static let useFixed = "gateUseFixed"
        static let fixed = "gateFixedDecibels"
        static let session = "currentSession"
        static let cuts = "sessionCuts"
    }

    private static let audioService = CBUUID(string: BraceletProtocol.serviceUUID)
    private static let audioData = CBUUID(string: BraceletProtocol.audioUUID)
    private static let control = CBUUID(string: BraceletProtocol.controlUUID)
    private static let linkSettings = CBUUID(string: BraceletProtocol.linkUUID)
    private var linkCharacteristic: CBCharacteristic?
    private static let events = CBUUID(string: BraceletProtocol.eventsUUID)
    /// Nil with an old band.
    private var eventsCharacteristic: CBCharacteristic?
    /// State announced by EVENTS during this connection.
    @Published private(set) var boardState: BoardState?
    /// End of the current pause, kept while out of range.
    @Published private(set) var pauseEnd: Date?
    /// Kept on disk: iOS can relaunch the app in the middle of a pause.
    private var pauseWatch = UserDefaults.standard.data(forKey: "whaPauseWatch")
        .flatMap { try? JSONDecoder().decode(PauseWatch.self, from: $0) } ?? PauseWatch() {
        didSet {
            if pauseWatch != oldValue { UserDefaults.standard.set(try? JSONEncoder().encode(pauseWatch), forKey: "whaPauseWatch") }
        }
    }
    /// Last time the band was reached.
    @Published private(set) var lastSeen = UserDefaults.standard.object(forKey: "whaLastSeen") as? Date
    private var reread: [BoardMarker] = []
    private var settleTask: Task<Void, Never>?
    private var settleBackground = UIBackgroundTaskIdentifier.invalid
    @Published private(set) var radioSettings: String?
    private static let batteryService = CBUUID(string: BraceletProtocol.batteryServiceUUID)
    private static let batteryLevel = CBUUID(string: BraceletProtocol.batteryLevelUUID)

    @Published private(set) var link: LinkState = .idle
    @Published private(set) var intent: RecordingIntent = .stopped
    /// Downtime log. Changes rarely: `downtimeRevision` notifies the screens.
    private(set) var downtime = DowntimeFile.load(DowntimeStore.url)
    @Published private(set) var downtimeRevision = 0
    private var downtimeCause: DowntimeCause?
    private var downtimeSaved: TimeInterval = -.infinity
    private var silenceBaseline = 0
    @Published private(set) var discovered: [DiscoveredBracelet] = []
    @Published private(set) var stats = SessionStats()
    @Published private(set) var disconnections = 0
    @Published private(set) var receivingAudio = false
    /// State announced by the band.
    @Published private(set) var boardRecording = false
    @Published private(set) var boardBacklog = 0
    @Published private(set) var boardFull = false
    /// Estimate in % from the voltage; nil if unknown (disconnected or powered over USB).
    @Published private(set) var batteryPercent: Int?
    @Published private(set) var usbPowered = false
    @Published private(set) var charging = false
    /// Wanted setting: the band does not send silences.
    @Published var skipSilence: Bool {
        didSet {
            UserDefaults.standard.set(skipSilence, forKey: Keys.skipSilence)
            send(.setGate, session: wantsGate ? 1 : 0)
        }
    }
    /// Opening margin of the gate above ambient noise, in dB (small = more sensitive).
    @Published var gateMargin: Int {
        didSet { UserDefaults.standard.set(gateMargin, forKey: Keys.margin) }
    }
    /// A sound shorter than this (tenths of a second) is not sent.
    @Published var minimumTenths: Int {
        didSet { UserDefaults.standard.set(minimumTenths, forKey: Keys.minimum) }
    }
    /// Fixed threshold (approximate dB, 20 to 80) instead of the adaptive one, to compare the two.
    @Published var useFixedThreshold: Bool {
        didSet { UserDefaults.standard.set(useFixedThreshold, forKey: Keys.useFixed) }
    }
    @Published var fixedDecibels: Int {
        didSet { UserDefaults.standard.set(fixedDecibels, forKey: Keys.fixed) }
    }
    @Published private(set) var boardGating = false
    @Published private(set) var gateOpen = false
    /// Live measurements, only while the "Sound level" screen is open.
    @Published private(set) var soundHistory: [SoundSample] = []
    private var viewingLevel = false
    /// Screens currently showing the measurements (Settings and Sound level).
    private var levelViewers: Set<String> = []
    /// Frames listened per session (silences included), and what the server has already confirmed.
    private var ledger = ListeningLedger(
        positions: (UserDefaults.standard.dictionary(forKey: "listenedFrames") as? [String: Int]) ?? [:],
        micOff: (UserDefaults.standard.dictionary(forKey: "micOffFrames") as? [String: Int]) ?? [:])
    private var reported: [String: Int] = (UserDefaults.standard.dictionary(forKey: "reportedFrames") as? [String: Int]) ?? [:]
    private var lastGateUptime: TimeInterval = -.infinity
    private var batteryReading: Int?
    /// Battery cycles, kept on the iPhone.
    @Published private(set) var batteryLog = BatteryHistoryFile.load()
    /// True once a message from the band has said whether it is on USB; before that, the measurement is not recorded.
    private var powerKnown = false
    private var unpluggedAt = Date.distantPast
    /// Receive speed, as a multiple of real time.
    @Published private(set) var speed = 0.0
    @Published private(set) var bestCatchUp = 0.0
    @Published private(set) var mtu = 0
    @Published private(set) var knownDevice: UUID?
    @Published private(set) var recordingsRevision = 0
    @Published private(set) var activeSegment: URL?
    @Published var notificationsDenied = false
    @Published var message: String?
    /// The band refused this iPhone or says it has forgotten it; false as soon as a connection succeeds.
    @Published private(set) var pairingLost = false
    @Published var retentionDays: Int {
        didSet { UserDefaults.standard.set(retentionDays, forKey: Keys.retention) }
    }
    @Published var segmentMinutes: Int {
        didSet {
            UserDefaults.standard.set(segmentMinutes, forKey: Keys.segment)
            session?.segmentDuration = Double(segmentMinutes) * 60
        }
    }

    let store: RecordingStore?
    let uploader = Uploader()
    let musicFilter = MusicFilter()
    private let telemetry = TelemetryReporter()
    private var boardFlashError = false
    private var ticks = 0
    private var lastPeriodic: TimeInterval = -.infinity
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var audioCharacteristic: CBCharacteristic?
    private var session: CaptureSession?
    private var lastAudioUptime: TimeInterval = -.infinity
    private var controlCharacteristic: CBCharacteristic?
    private var currentSession: UInt32 = 0
    /// The band has confirmed it is recording the current session.
    private var sessionConfirmed = false
    private var lastCommandUptime: TimeInterval = -.infinity
    private var lastAckUptime: TimeInterval = -.infinity
    private var sentAck: Acknowledgement?
    /// After an app relaunch: only resume if the band is still recording this session.
    private var speedWindow: (start: TimeInterval, frames: Int) = (0, 0)
    private var lastPacketUptime: TimeInterval = -.infinity
    private var lastRefreshUptime: TimeInterval = -.infinity
    private var lastTimeSent: TimeInterval = -.infinity
    private var retryingWrites = false
    private var timer: Timer?
    #if DEBUG
    /// Simulated band (launched with `-simBand <file>`), see `SimulatedBand` below.
    var simulated = false
    var sim = SimulatedBand()
    private var simTimer: Timer?
    #endif

    override init() {
        let defaults = UserDefaults.standard
        defaults.register(defaults: [Keys.retention: 7, Keys.segment: 1, Keys.skipSilence: true])
        skipSilence = defaults.bool(forKey: Keys.skipSilence)
        defaults.register(defaults: [Keys.margin: 5, Keys.minimum: 20])
        gateMargin = min(max(defaults.integer(forKey: Keys.margin), 1), 40)
        minimumTenths = min(max(defaults.integer(forKey: Keys.minimum), 0), 60)
        defaults.register(defaults: [Keys.fixed: 50])
        useFixedThreshold = defaults.bool(forKey: Keys.useFixed)
        fixedDecibels = min(max(defaults.integer(forKey: Keys.fixed), 20), 80)
        retentionDays = defaults.integer(forKey: Keys.retention)
        segmentMinutes = defaults.integer(forKey: Keys.segment)
        knownDevice = defaults.string(forKey: Keys.device).flatMap(UUID.init(uuidString:))

        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        store = try? RecordingStore(directory: support.appendingPathComponent("Recordings", isDirectory: true))
        super.init()
        if store == nil { message = "The recording folder could not be created." }
        AudioExports.removeAll()
        currentSession = UInt32(clamping: defaults.integer(forKey: Keys.session))
        // "I want to record" is the normal state and survives relaunches, iPhone restarts and charging;
        // only the Stop button (remembered) removes it.
        intent = knownDevice == nil || defaults.bool(forKey: Keys.userStopped) ? .stopped : .recording
        if downtime.launch(at: Date()) != nil { saveDowntime(force: true) }
        session = makeSession()
        let saved = defaults.dictionary(forKey: Keys.cuts) as? [String: Double] ?? [:]
        for (key, value) in saved {
            if let id = UInt32(key) { session?.cuts[id] = Date(timeIntervalSince1970: value) }
        }
        uploader.musicFilter = musicFilter
        uploader.markers = try? MarkerStore(directory: support.appendingPathComponent("Markers", isDirectory: true),
                                            protection: RecordingStore.protection)
        uploader.closedSegments = { [weak self] in
            guard let self else { return [] }
            let all = (try? self.store?.segmentURLs()) ?? []
            return all.filter { $0.lastPathComponent != self.activeSegment?.lastPathComponent }
        }
        purge()
        uploader.sweep()

        central = CBCentralManager(delegate: self, queue: .main,
                                   options: [CBCentralManagerOptionRestoreIdentifierKey: "Bracelet.central"])
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        #if DEBUG
        startSimulatedBand()
        #endif
    }

    /// What the code only knows through the Bluetooth characteristics (absent from a simulated band).
    private var hasAudioLink: Bool {
        #if DEBUG
        return audioCharacteristic != nil || simulated
        #else
        return audioCharacteristic != nil
        #endif
    }

    private var hasEventsLink: Bool {
        #if DEBUG
        return eventsCharacteristic != nil || simulated
        #else
        return eventsCharacteristic != nil
        #endif
    }

    private var bluetoothPoweredOn: Bool {
        #if DEBUG
        if simulated { return sim.bluetoothOn }
        #endif
        return central.state == .poweredOn
    }

    var isConnectedAndReady: Bool { link == .ready }

    /// Still or paused during a requested recording.
    var micHold: MicHold? {
        guard intent == .recording else { return nil }
        return MicHold.current(state: boardState, pauseEnd: pauseEnd, connected: link == .ready, now: Date())
    }

    private var micOff: Bool { boardState?.micOff == true }

    // MARK: - User commands

    func scan() {
        guard central.state == .poweredOn else { return }
        discovered = []
        link = .scanning
        // Already connected to the system (by another app): it then no longer advertises.
        for p in central.retrieveConnectedPeripherals(withServices: [Self.audioService]) {
            discovered.append(DiscoveredBracelet(peripheral: p, name: p.name ?? "Unnamed", rssi: nil))
        }
        central.scanForPeripherals(withServices: [Self.audioService])
    }

    func stopScan() {
        central.stopScan()
        if link == .scanning { link = .idle }
    }

    func select(_ item: DiscoveredBracelet) {
        central.stopScan()
        knownDevice = item.id
        UserDefaults.standard.set(item.id.uuidString, forKey: Keys.device)
        beginNewSession()
        setIntent(.recording)
        connect(item.peripheral)
    }

    func forgetDevice() {
        stopRecording()
        pairingLost = false
        WhaNotifications.cancel(.unpaired)
        knownDevice = nil
        UserDefaults.standard.removeObject(forKey: Keys.device)
        if let peripheral { central.cancelPeripheralConnection(peripheral) }
        resetPeripheral()
        peripheral = nil
        pauseEnd = nil
        pauseWatch = PauseWatch()
        discovered = []
        link = .idle
    }

    /// End of pairing: listening is already the normal state, what remains is asking for notifications.
    func listen() {
        guard knownDevice != nil else { return }
        RecordingNotifier.requestAuthorization()
        message = nil
        if intent != .recording { setIntent(.recording) }
    }

    /// Pause requested from the app (command 10); 0 ends it. The band answers through EVENTS.
    /// - Returns: false if the band cannot be reached.
    func pauseBand(seconds: UInt32) -> Bool {
        #if DEBUG
        if simulated { return simulatedPause(seconds: seconds) }
        #endif
        guard eventsCharacteristic != nil, send(.pause, session: seconds) else { return false }
        pauseWatch.appAsked(seconds: seconds)
        if seconds == 0 { WhaNotifications.cancel(.paused(until: .distantPast)) }
        readEvents()
        return true
    }

    private func noteSeen() {
        lastSeen = Date()
        UserDefaults.standard.set(lastSeen, forKey: "whaLastSeen")
    }

    /// The Stop button: the only pause wanted from the app, along with the band's triple tap. It lasts until "Resume".
    func stopByUser() {
        guard knownDevice != nil, intent == .recording else { return }
        UserDefaults.standard.set(true, forKey: Keys.userStopped)
        UserDefaults.standard.synchronize()  // a wanted stop must not be lost if the app is killed right away
        WhaNotifications.cancel(.silent)
        WhaNotifications.cancel(.disconnected)
        endSession()
        setIntent(.stopped)
        refresh()
    }

    func resumeByUser() {
        guard knownDevice != nil, intent == .stopped else { return }
        UserDefaults.standard.set(false, forKey: Keys.userStopped)
        beginNewSession()
        setIntent(.recording)
        sendStart()
        refresh()
    }

    /// Only when the band is forgotten.
    private func stopRecording() {
        UserDefaults.standard.set(false, forKey: Keys.userStopped)
        WhaNotifications.cancel(.disconnected)
        WhaNotifications.cancel(.silent)
        guard intent != .stopped else { return }
        endSession()
        setIntent(.stopped)
        refresh()
        RecordingNotifier.clear()
        purge()
    }

    private var lastLevelCommand: TimeInterval = -.infinity
    private func now2() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// Sent when the slider is released, and at each connection (the band returns to its default settings after a reboot).
    func sendSensitivity() {
        send(.sensitivity, session: UInt32(gateMargin))
        send(.minimumDuration, session: UInt32(minimumTenths))
        send(.fixedThreshold, session: useFixedThreshold ? UInt32(fixedDecibels) : 0)
    }

    func setViewingLevel(_ wanted: Bool, by viewer: String) {
        if wanted { levelViewers.insert(viewer) } else { levelViewers.remove(viewer) }
        let on = !levelViewers.isEmpty
        guard on != viewingLevel else { return }
        viewingLevel = on
        // Moving from one screen to another, the curve is kept.
        if on, Date().timeIntervalSince(soundHistory.last?.time ?? .distantPast) > 5 { soundHistory = [] }
        sendLevelViewing()
    }

    private func sendLevelViewing() {
        if send(.viewLevel, session: viewingLevel ? 1 : 0) { lastLevelCommand = now2() }
    }

    /// The capture position also advances during silences; the microphone-off time is subtracted from it.
    private func noteListening(_ packet: AudioPacket) {
        // Before discovery (relaunch by iOS), it is not yet known whether this band announces its off time.
        guard hasAudioLink else { return }
        let events = hasEventsLink
        // A status message, or the app's most recent session: it is the band's current session.
        if events, packet.frames.isEmpty || packet.session == currentSession,
           ledger.setBoardSession(packet.session) {
            readEvents()
        }
        // With the microphone off, a plain status message does not advance the listening time.
        if packet.frames.isEmpty, micOff { return }
        let position = Int(packet.index) + packet.frames.count
        let age = Date().timeIntervalSince1970 - Double(packet.session)
        guard position > 0, age > -3600, age < 30 * 86400 else { return }
        ledger.note(session: packet.session, position: position, events: events, at: now2())
    }

    private func reportListeningIfNeeded() {
        let oldest = Date().timeIntervalSince1970 - 14 * 86400
        ledger.forget { (Double($0) ?? 0) <= oldest }
        let listened = ledger.listened(at: now2())
        reported = reported.filter { listened[$0.key] != nil }
        saveLedger()
        var changed: [UInt32: Int] = [:]
        for (key, value) in listened where value > reported[key] ?? 0 {
            if let id = UInt32(key) { changed[id] = value }
        }
        uploader.reportListening(changed) { [weak self] confirmed in
            guard let self else { return }
            for (id, value) in confirmed { reported[String(id)] = value }
            UserDefaults.standard.set(reported, forKey: "reportedFrames")
        }
    }

    private func saveLedger() {
        UserDefaults.standard.set(ledger.positions, forKey: "listenedFrames")
        UserDefaults.standard.set(ledger.micOff, forKey: "micOffFrames")
    }

    // MARK: - Band events (gestures)

    private func readEvents() {
        guard let peripheral, peripheral.state == .connected, let eventsCharacteristic else { return }
        peripheral.readValue(for: eventsCharacteristic)
    }

    private func handle(_ events: BoardEvents) {
        let previous = boardState
        boardState = events.state
        pauseEnd = events.state == .paused ? Date().addingTimeInterval(events.pauseRemaining) : nil
        let increase = ledger.noteMicOff(events.micOffFrames)
        if increase > 0 {
            session?.noteMicOff(increase)
            saveLedger()
        }
        keep(events.markers)
        notePause(events)
        guard previous != events.state else { return }
        defer { diagnose() }
        if events.state == .paused, let pauseEnd { announcePause(until: pauseEnd, remaining: events.pauseRemaining) }
        if events.state.micOff {
            gateOpen = false
            receivingAudio = false
            // The next message may only come in 10 min: confirm and close right away.
            closeUpSegment()
            scheduleSettle()
        } else {
            cancelSettle()
            // Time for the first messages to arrive.
            lastAudioUptime = now2()
        }
    }

    /// Each marker is written to disk before being acknowledged to the band.
    private func keep(_ markers: [BoardMarker]) {
        // A marker from a band without the time will be given again once dated.
        let markers = markers.filter { !BraceletProtocol.isProvisional(session: $0.session) }
        guard !markers.isEmpty, let store = uploader.markers else { return }
        var saved = 0
        for marker in markers {
            // Like sound: nothing following a requested stop is transmitted.
            let discard = session?.cuts[marker.session].map { marker.date > $0 } ?? false
            do { try store.save(marker, discard: discard) } catch {
                NSLog("wha marker save error: %@", String(describing: error))
                continue
            }
            saved += 1
            // Possible before `link` is ready: EVENTS is subscribed before audio.
            if let peripheral, peripheral.state == .connected, let controlCharacteristic {
                peripheral.writeValue(BraceletProtocol.command(.acknowledgeMarker, session: marker.id),
                                      for: controlCharacteristic, type: .withResponse)
            }
        }
        // Eight at most per message: read again to get the rest (once per identical list).
        if markers.count == BoardEvents.maxMarkers, saved == markers.count, markers != reread {
            reread = markers
            readEvents()
        }
        uploader.sendMarkers()
    }

    private func announcePause(until end: Date, remaining: TimeInterval) {
        let last = UserDefaults.standard.double(forKey: "announcedPauseEnd")
        // The same pause, seen again after a reconnection, is only announced once.
        guard remaining > 0, abs(end.timeIntervalSince1970 - last) > 120 else { return }
        UserDefaults.standard.set(end.timeIntervalSince1970, forKey: "announcedPauseEnd")
        WhaNotifications.cancel(.resumed)
        WhaNotifications.post(.paused(until: end))
    }

    /// The band has neither light nor vibrator: every resume after a pause is announced ("Listening again"),
    /// whether it comes from a second triple tap, expiry or the app.
    private func notePause(_ events: BoardEvents) {
        let end = pauseWatch.end
        let outcome = pauseWatch.note(state: events.state, remaining: events.pauseRemaining, now: Date())
        guard outcome != .nothing else { return }
        // The next pause, even very close, will be announced.
        UserDefaults.standard.removeObject(forKey: "announcedPauseEnd")
        // Not for a pause that ended long ago and is only seen now.
        guard events.state == .listening, let end, end.timeIntervalSinceNow > -5 * 60 else { return }
        WhaNotifications.cancel(.paused(until: .distantPast))
        WhaNotifications.post(.resumed)
    }

    /// Immediate acknowledgement (after writing to disk), then closing the segment to upload it.
    private func closeUpSegment() {
        acknowledgeIfDue(now: true)
        perform { try session?.close() }
    }

    /// With the microphone off, the band still sends the delayed sound then goes quiet for 10 min: 5 s after the
    /// last packet, confirm and close; 20 s later, a second upload attempt (music filter pending).
    private func scheduleSettle() {
        cancelSettle()
        settleBackground = UIApplication.shared.beginBackgroundTask { [weak self] in
            MainActor.assumeIsolated {
                self?.settle()
                self?.cancelSettle()
            }
        }
        settleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(ListeningLedger.settle + 0.5))
            guard !Task.isCancelled else { return }
            self?.settle()
            try? await Task.sleep(for: .seconds(18))
            guard !Task.isCancelled else { return }
            self?.uploader.sweep()
            self?.cancelSettle()
        }
    }

    private func cancelSettle() {
        settleTask?.cancel()
        settleTask = nil
        if settleBackground != .invalid {
            UIApplication.shared.endBackgroundTask(settleBackground)
            settleBackground = .invalid
        }
    }

    private func settle() {
        guard micOff else { return }
        closeUpSegment()
        reportListeningIfNeeded()
        uploader.sweep()
    }

    private func beginNewSession() {
        // Always increasing, even after two presses within the same second.
        currentSession = max(UInt32(Date().timeIntervalSince1970), currentSession &+ 1)
        UserDefaults.standard.set(Int(currentSession), forKey: Keys.session)
        sessionConfirmed = false
    }

    /// Pause or stop: nothing captured after this instant will be kept, even if the band is out of range.
    private func endSession() {
        let now = Date()
        session?.cuts[currentSession] = now
        var saved = UserDefaults.standard.dictionary(forKey: Keys.cuts) as? [String: Double] ?? [:]
        saved[String(currentSession)] = now.timeIntervalSince1970
        UserDefaults.standard.set(saved, forKey: Keys.cuts)
        send(.stop)
    }

    @discardableResult
    private func send(_ command: BraceletProtocol.Command, session id: UInt32 = 0, sequence: UInt32 = 0) -> Bool {
        #if DEBUG
        if simulated { return simulatedCommand(command, session: id) }
        #endif
        guard let peripheral, peripheral.state == .connected, let controlCharacteristic, link == .ready else { return false }
        peripheral.writeValue(BraceletProtocol.command(command, session: id, sequence: sequence),
                              for: controlCharacteristic, type: .withResponse)
        return true
    }

    private func sendStart() {
        if send(.start, session: currentSession) { lastCommandUptime = ProcessInfo.processInfo.systemUptime }
    }

    /// Makes the band record, based on each message received.
    private func reconcile(_ packet: AudioPacket) {
        guard intent == .recording else { return }
        let uptime = ProcessInfo.processInfo.systemUptime
        if packet.recording, packet.session == currentSession { sessionConfirmed = true }
        let step = KeepRecording.next(recording: packet.recording, status: packet.frames.isEmpty, charging: packet.charging,
                                      session: packet.session, current: currentSession,
                                      confirmed: sessionConfirmed, stoppedByApp: session?.cuts[packet.session] != nil, now: Date())
        switch step {
        case .nothing:
            break
        case .adopt(let id):
            // A session already stopped by the app does not resume: its sound would be discarded.
            if session?.cuts[id] != nil { restart(uptime) } else {
                currentSession = id
                UserDefaults.standard.set(Int(id), forKey: Keys.session)
                sessionConfirmed = true
            }
        case .start(let newSession):
            guard uptime - lastCommandUptime > 3 else { return }
            if newSession { beginNewSession() }
            sendStart()
        }
    }

    private func restart(_ uptime: TimeInterval) {
        guard uptime - lastCommandUptime > 3 else { return }
        beginNewSession()
        sendStart()
    }

    /// The time, which the band loses on every reboot. Written even before the link is "ready".
    private func sendTime() {
        guard let peripheral, peripheral.state == .connected, let controlCharacteristic else { return }
        lastTimeSent = ProcessInfo.processInfo.systemUptime
        peripheral.writeValue(BraceletProtocol.command(.time, session: UInt32(Date().timeIntervalSince1970)),
                              for: controlCharacteristic, type: .withResponse)
    }

    /// Acknowledgement of reception, at most once per second, and only after writing to disk.
    private func acknowledgeIfDue(now: Bool = false) {
        let uptime = ProcessInfo.processInfo.systemUptime
        guard now || uptime - lastAckUptime >= 1, link == .ready else { return }
        perform {
            guard let ack = try session?.flushForAcknowledgement(), ack != sentAck else { return }
            if send(.acknowledge, session: ack.session, sequence: ack.sequence) {
                sentAck = ack
                lastAckUptime = uptime
            }
        }
    }

    // MARK: - Reading for the voice print

    /// During the reading, silence filtering is off (temporarily: the user's setting does not change).
    private var voiceReadingHold = false
    /// Capture time of the last frame received.
    private var lastFrameDate: Date?
    private var wantsGate: Bool { skipSilence && !voiceReadingHold }

    /// Step 2 of the take: silence filtering off, start noted. Nil if the band is not ready.
    func beginVoiceReading() -> Date? {
        guard link == .ready, !charging, !usbPowered, boardState != .paused else { return nil }
        voiceReadingHold = true
        if send(.setGate, session: 0) { lastGateUptime = now2() }
        return Date()
    }

    /// Silence filtering returns to what the user wants.
    func endVoiceReadingHold() {
        guard voiceReadingHold else { return }
        voiceReadingHold = false
        if send(.setGate, session: wantsGate ? 1 : 0) { lastGateUptime = now2() }
    }

    /// Step 3: waits for a message dated after `end` with zero backlog, closes the segment right away, then
    /// returns the segments overlapping the reading. Nil if the band disconnected before returning everything.
    func finishVoiceReading(from start: Date, to end: Date) async -> [SegmentSpan]? {
        let deadline = now2() + 20
        while now2() < deadline {
            if link != .ready { return nil }
            if let lastFrameDate, lastFrameDate >= end, boardBacklog == 0 { break }
            try? await Task.sleep(for: .milliseconds(200))
        }
        guard link == .ready else { return nil }
        closeUpSegment()
        return voiceSegments(from: start, to: end)
    }

    private func voiceSegments(from start: Date, to end: Date) -> [SegmentSpan] {
        guard let store, let urls = try? store.segmentURLs() else { return [] }
        let spans: [SegmentSpan] = urls.prefix(8).compactMap { url in
            guard let contents = try? SegmentReader.read(url) else { return nil }
            let from = Int(contents.startDate.timeIntervalSince1970 * 1000)
            return SegmentSpan(name: url.lastPathComponent, from: from, to: from + Int(contents.lastOffsetMs))
        }
        return spans.filter { $0.to >= Int(start.timeIntervalSince1970 * 1000) && $0.from <= Int(end.timeIntervalSince1970 * 1000) }
    }

    // MARK: - Files

    func delete(_ url: URL) {
        guard url.lastPathComponent != activeSegment?.lastPathComponent else { return }
        do {
            try store?.delete(url)
            AudioExports.removeAll()
        } catch {
            message = "Could not delete: \(error.localizedDescription)"
        }
        recordingsRevision += 1
    }

    func deleteAll() {
        guard let urls = try? store?.segmentURLs() else { return }
        urls.forEach(delete)
    }

    /// Retention only applies while the app is running: launch, return to foreground, end of segment.
    func purge() {
        do {
            let removed = try store?.purge(retentionDays: retentionDays, keeping: activeSegment) ?? 0
            if removed > 0 { recordingsRevision += 1 }
        } catch {
            message = "Could not clean up old files: \(error.localizedDescription)"
        }
    }

    // MARK: - Lifecycle

    func appBecameActive() {
        RecordingNotifier.clear()
        purge()
        musicFilter.sample(force: true)
        uploader.sweep()
        Task { notificationsDenied = await RecordingNotifier.isDenied() }
    }

    // MARK: - Internal

    private func makeSession() -> CaptureSession? {
        guard let store else { return nil }
        return CaptureSession(
            directory: store.directory,
            segmentDuration: Double(segmentMinutes) * 60,
            protection: RecordingStore.protection,
            onSegmentOpened: { [weak self] url in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    try? RecordingStore.excludeFromBackup(url)
                    self.activeSegment = url
                    self.recordingsRevision += 1
                }
            },
            onSegmentClosed: { [weak self] url in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.activeSegment = nil
                    self.recordingsRevision += 1
                    self.purge()
                    self.musicFilter.sample(force: true)
                    self.uploader.sweep()
                }
            })
    }

    private func setIntent(_ value: RecordingIntent) {
        intent = value
        UserDefaults.standard.set(value.rawValue, forKey: Keys.intent)
    }

    /// Subscribes at connection: the band can then return what it kept in memory.
    private func subscribe() {
        guard let peripheral, peripheral.state == .connected, let audioCharacteristic, controlCharacteristic != nil else { return }
        // EVENTS first: the state is known when the first audio packets arrive. The read covers
        // the case of an already active subscription (relaunch by iOS), which triggers no notification.
        sendTime()
        if let eventsCharacteristic {
            peripheral.setNotifyValue(true, for: eventsCharacteristic)
            peripheral.readValue(for: eventsCharacteristic)
        }
        peripheral.setNotifyValue(true, for: audioCharacteristic)
    }

    private func perform(_ work: () throws -> Void) {
        do { try work() } catch { retryWrites("Write error: \(error.localizedDescription). Trying again in 30 s.") }
    }

    /// Connection refused: connections resume by themselves, so the alert is only given once.
    /// The Bluetooth errors that mean "pairing lost", not "out of range".
    private static func meansPairingLost(_ error: Error?) -> Bool {
        if let e = error as? CBError { return e.code == .peerRemovedPairingInformation }
        if let e = error as? CBATTError { return e.code == .insufficientAuthentication || e.code == .insufficientEncryption }
        return false
    }

    /// A single alert, until the next successful connection. Vaguer alerts are removed.
    private func notePairingLost() {
        WhaNotifications.cancel(.silent)
        WhaNotifications.cancel(.disconnected)
        guard !pairingLost else { return }
        pairingLost = true
        WhaNotifications.post(.unpaired)
    }

    private func linkRefused(_ text: String) {
        guard message != text else { return }
        message = text
        RecordingNotifier.showFailure(text)
    }

    /// Cannot write (storage full...): nothing is acknowledged, the band keeps the sound and carries on.
    /// New attempt 30 s later; reconnecting makes it resend everything not yet acknowledged.
    private func retryWrites(_ text: String) {
        message = text
        guard !retryingWrites else { return }
        retryingWrites = true
        RecordingNotifier.showFailure(text)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            self?.reopen()
        }
    }

    private func reopen() {
        retryingWrites = false
        try? session?.close()
        let cuts = session?.cuts ?? [:]
        session = makeSession()
        session?.cuts = cuts
        sentAck = nil
        message = nil
        if let peripheral, peripheral.state == .connected { central.cancelPeripheralConnection(peripheral) }
    }

    /// Connection said to be fine but silent: it is rebuilt. Messages arrive every 5 s while listening,
    /// every 10 min with the microphone off.
    private func watchLink() {
        let uptime = ProcessInfo.processInfo.systemUptime
        // After a suspension by iOS, silence proves nothing: the count starts again.
        if uptime - lastRefreshUptime > 5 { lastPacketUptime = max(lastPacketUptime, uptime) }
        lastRefreshUptime = uptime
        guard link == .ready, intent == .recording, let peripheral else { return }
        if uptime - lastPacketUptime > (micOff || charging ? 11 * 60 : 30) {
            lastPacketUptime = uptime
            central.cancelPeripheralConnection(peripheral)
        }
    }

    /// Every 30 s of clock time. Also called when a message is received: in the background, the timer
    /// only runs when Bluetooth wakes the app: every 5 s while listening, every 10 min if the
    /// band is still, paused or stopped (see `scheduleSettle`).
    private func periodicWork() {
        let uptime = ProcessInfo.processInfo.systemUptime
        guard uptime - lastPeriodic >= 30 else { return }
        lastPeriodic = uptime
        if intent == .recording { WhaNotifications.post(.silent, after: WhaNotifications.silenceDelay) }
        uploader.sweep()
        warnWhy()
        reportListeningIfNeeded()
        refreshRadioSettings()
        diagnose()
    }

    /// Reading for monitoring; `TelemetryReporter` only keeps the changes and one point every 5 min.
    private func diagnose() {
        var r = TelemetryRecord()
        if link == .ready { r.link = "ready" }
        else if case .bluetoothUnavailable = link { r.link = "bluetooth_off" }
        if link == .ready, powerKnown {
            switch boardState {
            case .listening: r.state = "listening"
            case .still: r.state = "still"
            case .paused: r.state = "paused"
            case .off: r.state = "off"
            case nil: r.state = "unknown"
            }
            r.usb = usbPowered
            r.charging = charging
            r.full = boardFull
            r.flashError = boardFlashError
            r.battery = batteryPercent
            r.backlogSeconds = (Double(boardBacklog) * BraceletProtocol.frameDurationSeconds).rounded()
            r.speed = (speed * 10).rounded() / 10
            r.session = currentSession
        }
        r.marginDecibels = gateMargin
        r.minimumTenths = minimumTenths
        r.upload = uploader.failure
        let counted = session?.stats ?? stats
        r.saved = counted.framesSaved
        r.silent = counted.silentFrames
        r.micOff = counted.micOffFrames
        r.missing = counted.missingFrames
        r.dropped = counted.boardDropped
        telemetry.note(r)
    }

    func refreshRadioSettings() {
        guard link == .ready, let peripheral, let linkCharacteristic else { return }
        peripheral.readValue(for: linkCharacteristic)
    }

    private func refresh() {
        watchLink()
        // Closing a segment without data for 10 s, to upload it.
        perform { try session?.closeIfIdle(now: Date()) }
        acknowledgeIfDue()
        if let session, stats != session.stats { stats = session.stats }
        let uptime = ProcessInfo.processInfo.systemUptime
        // In silence, the band only sends a status every 5 s.
        let receiving = uptime - lastAudioUptime < 7 && boardRecording && !micOff
        if link != .ready, let pauseEnd, pauseEnd <= Date() { self.pauseEnd = nil }
        // A START that had no effect: with no message for 10 min, the timer repeats it.
        if boardState == .off, intent == .recording, !sessionConfirmed, !charging,
           uptime - lastCommandUptime > 5 { sendStart() }
        if receivingAudio != receiving { receivingAudio = receiving }
        if uptime - speedWindow.start >= 5 {
            speed = Double(speedWindow.frames) * BraceletProtocol.frameDurationSeconds / (uptime - speedWindow.start)
            if boardBacklog > 250 { bestCatchUp = max(bestCatchUp, speed) }
            speedWindow = (uptime, 0)
        }
        trackDowntime(uptime: uptime)
        // New upload attempt every 30 s while the app is running.
        periodicWork()
    }

    /// Warns when nothing is recorded or arrives, whatever the reason.
    private func warnWhy() {
        guard !isSampleRun, knownDevice != nil else { return }
        var o = DowntimeObservation()
        if case .bluetoothUnavailable = link { o.link = .bluetoothOff } else if link != .ready { o.link = .away }
        o.userStopped = intent == .stopped
        o.pauseUntil = pauseEnd
        o.charging = charging && link == .ready
        o.boardOff = link == .ready && boardState == .off && !charging
        o.memoryFull = link == .ready && boardFull
        WhaNotifications.why(o.cause(now: Date()), music: musicFilter.enabled && musicFilter.deletingNow,
                             notSending: uploader.pending > 0 && uploader.failure != "ok")
    }

    /// One downtime reason at a time, dated; skipped silence is counted per day.
    private func trackDowntime(uptime: TimeInterval) {
        guard !isSampleRun else { return }
        #if DEBUG
        if sim.frozen { return }
        #endif
        let now = Date()
        var o = DowntimeObservation()
        if knownDevice != nil {
            if case .bluetoothUnavailable = link { o.link = .bluetoothOff } else if link != .ready { o.link = .away }
            o.userStopped = intent == .stopped
            o.pauseUntil = pauseEnd
            o.charging = charging && link == .ready
            o.boardOff = link == .ready && boardState == .off && !charging
            o.memoryFull = link == .ready && boardFull
        }
        let cause = knownDevice == nil ? nil : o.cause(now: now)
        downtime.observe(cause, at: now, quiet: charging || micOff)
        let silent = session?.stats.silentFrames ?? 0
        if silent >= silenceBaseline, silenceBaseline > 0 {
            let day = DowntimeTimeline.dayKey(now, calendar: .current)
            downtime.addSilence(Double(silent - silenceBaseline) * BraceletProtocol.frameDurationSeconds, day: day)
        }
        silenceBaseline = silent
        if cause != downtimeCause {
            downtimeCause = cause
            downtimeRevision += 1
            saveDowntime(force: true)
        } else {
            saveDowntime(force: false)
        }
    }

    private func saveDowntime(force: Bool) {
        let uptime = ProcessInfo.processInfo.systemUptime
        guard force || uptime - downtimeSaved >= 30 else { return }
        downtimeSaved = uptime
        DowntimeFile.save(downtime, to: DowntimeStore.url)
    }

    private var isSampleRun: Bool {
        #if DEBUG
        return WhaSample.screen != nil
        #else
        return false
        #endif
    }

    private func connect(_ p: CBPeripheral) {
        peripheral = p
        p.delegate = self
        link = .connecting
        // A connection request does not expire: it will succeed when the band reappears, even in the background.
        central.connect(p)
    }

    private func reconnectKnownDevice() {
        guard central.state == .poweredOn, let knownDevice,
              let p = central.retrievePeripherals(withIdentifiers: [knownDevice]).first else { return }
        if p.state == .connected {
            peripheral = p
            p.delegate = self
            discover(p)
        } else {
            connect(p)
        }
    }

    /// The first minute after unplugging is ignored: the value may date from before the charge.
    private func logBattery() {
        if powerKnown { WhaNotifications.battery(percent: batteryReading, onPower: usbPowered) }
        guard powerKnown, !usbPowered, let percent = batteryReading, Date().timeIntervalSince(unpluggedAt) > 60 else { return }
        updateBatteryLog { $0.record(percent: percent, at: Date()) }
    }

    private func updateBatteryLog(_ change: (inout BatteryLog) -> Void) {
        var log = batteryLog
        change(&log)
        guard log != batteryLog else { return }
        batteryLog = log
        BatteryHistoryFile.save(log)
    }

    private func discover(_ p: CBPeripheral) {
        link = .discovering
        p.discoverServices([Self.audioService, Self.batteryService])
    }

    private func resetPeripheral() {
        audioCharacteristic = nil
        controlCharacteristic = nil
        linkCharacteristic = nil
        eventsCharacteristic = nil
        boardState = nil
        reread = []
        cancelSettle()
        ledger.connectionLost()
        radioSettings = nil
        batteryReading = nil
        batteryPercent = nil
        usbPowered = false
        powerKnown = false
        charging = false
        sentAck = nil
    }

    private func linkLost() {
        // May be called twice (Bluetooth off then disconnection): count only one interruption.
        let wasReady = link == .ready
        resetPeripheral()
        if wasReady {
            telemetry.linkLost(bluetoothOff: !bluetoothPoweredOn)
            noteSeen()
            if intent == .recording, knownDevice != nil {
                WhaNotifications.post(.disconnected, after: WhaNotifications.disconnectDelay)
            }
            session?.connectionLost()
            if intent == .recording { disconnections += 1 }
            link = .connecting
        }
    }

}

extension BraceletManager: @preconcurrency CBCentralManagerDelegate {
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        guard let p = peripherals.first(where: { $0.identifier == knownDevice }) else { return }
        peripheral = p
        p.delegate = self
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        centralStateChanged(central.state)
    }

    func centralStateChanged(_ state: CBManagerState) {
        switch state {
        case .poweredOn:
            WhaNotifications.cancel(.bluetoothOff)
            link = .idle
            reconnectKnownDevice()
        case .poweredOff, .resetting:
            if state == .poweredOff, intent == .recording { WhaNotifications.post(.bluetoothOff) }
            linkLost()
            WhaNotifications.cancel(.disconnected)
            link = .bluetoothUnavailable("Bluetooth is off or resetting.")
        case .unauthorized:
            linkLost()
            link = .bluetoothUnavailable("Allow Bluetooth in iOS Settings > Wha.")
        case .unsupported:
            link = .bluetoothUnavailable("Bluetooth LE is not available (as in the Simulator).")
        default:
            break
        }
        diagnose()
    }

    func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? p.name ?? "Unnamed"
        let item = DiscoveredBracelet(peripheral: p, name: name, rssi: RSSI.intValue)
        if let i = discovered.firstIndex(where: { $0.id == item.id }) {
            discovered[i] = item
        } else {
            discovered.append(item)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        guard p.identifier == knownDevice else { central.cancelPeripheralConnection(p); return }
        discover(p)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        guard p.identifier == knownDevice else { return }
        if Self.meansPairingLost(error) { notePairingLost() }
        connect(p)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        guard p.identifier == knownDevice else { return }
        linkLost()
        if Self.meansPairingLost(error) { notePairingLost() }
        if central.state == .poweredOn { connect(p) }
        diagnose()
    }
}

extension BraceletManager: @preconcurrency CBPeripheralDelegate {
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let service = p.services?.first(where: { $0.uuid == Self.audioService }) else {
            link = .incompatible("The band service was not found.")
            return
        }
        p.discoverCharacteristics([Self.audioData, Self.control, Self.linkSettings, Self.events], for: service)
        if let battery = p.services?.first(where: { $0.uuid == Self.batteryService }) {
            p.discoverCharacteristics([Self.batteryLevel], for: battery)
        }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if service.uuid == Self.batteryService {
            for c in service.characteristics ?? [] where c.uuid == Self.batteryLevel {
                p.setNotifyValue(true, for: c)
                p.readValue(for: c)
            }
            return
        }
        audioCharacteristic = service.characteristics?.first(where: { $0.uuid == Self.audioData })
        linkCharacteristic = service.characteristics?.first(where: { $0.uuid == Self.linkSettings })
        controlCharacteristic = service.characteristics?.first(where: { $0.uuid == Self.control })
        eventsCharacteristic = service.characteristics?.first(where: { $0.uuid == Self.events })
        guard audioCharacteristic != nil, controlCharacteristic != nil else {
            link = .incompatible("This band version is incompatible.")
            return
        }
        subscribe()
    }

    func peripheral(_ p: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        resetPeripheral()
        discover(p)
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        guard c.uuid == Self.audioData else { return }
        if let error {
            if Self.meansPairingLost(error) { notePairingLost() }
            linkRefused("The band refused the connection (\(error.localizedDescription)). If this iPhone is not paired yet, make the band forget the old device: unplug and replug the charger 5 times within 30 s. This erases the pairing.")
        } else if c.isNotifying {
            link = .ready
            noteSeen()
            WhaNotifications.cancel(.disconnected)
            pairingLost = false
            WhaNotifications.cancel(.unpaired)
            sendSensitivity()
            mtu = p.maximumWriteValueLength(for: .withoutResponse) + 3
        }
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        // Every wake-up by the band is a chance to read the audio output (at most every 5 s).
        musicFilter.sample()
        if c.uuid == Self.linkSettings {
            let b = [UInt8](c.value ?? Data())
            if error == nil, b.count == 6 {
                let v = (0..<3).map { Int(b[2 * $0]) | Int(b[2 * $0 + 1]) << 8 }
                let interval = Double(v[0]) * 1.25
                radioSettings = String(format: "%.0f ms, may skip %d (answers every %.2f s when idle), drop after %.0f s",
                                       interval, v[1], interval * Double(v[1] + 1) / 1000, Double(v[2]) / 100)
            }
            return
        }
        if c.uuid == Self.events {
            if error == nil, let value = c.value { receiveEvents(value) }
            return
        }
        if c.uuid == Self.batteryLevel {
            receiveBattery(c.value)
            return
        }
        guard c.uuid == Self.audioData, error == nil, let value = c.value else { return }
        receiveAudio(value, notifying: c.isNotifying, maxWrite: p.maximumWriteValueLength(for: .withoutResponse))
    }
}

extension BraceletManager {
    /// EVENTS characteristic: same code for real Bluetooth and the simulated band (DEBUG).
    func receiveEvents(_ value: Data) {
        guard let events = BoardEvents(value) else { return }
        handle(events)
        periodicWork()
    }

    /// Battery level (service 180F).
    func receiveBattery(_ value: Data?) {
        // 255: the band has no valid measurement.
        // 0 means "not measured yet" (before the first charge): a really flat band is switched off.
            batteryReading = value?.first.map(Int.init).flatMap { (1...100).contains($0) ? $0 : nil }
        batteryPercent = usbPowered ? nil : batteryReading
        logBattery()
    }

    /// AUDIO characteristic: a message from the band, frames or plain status.
    func receiveAudio(_ value: Data, notifying: Bool, maxWrite: Int) {
        guard let packet = AudioPacket(value) else { return }
        lastPacketUptime = ProcessInfo.processInfo.systemUptime
        if packet.usbPowered {
            if !powerKnown || !usbPowered { updateBatteryLog { $0.close() } }
        } else if usbPowered {
            unpluggedAt = Date()
        }
        // Band rebooted, time unknown: nothing to record here before it has received it.
        let timeless = BraceletProtocol.isProvisional(session: packet.session) && packet.frames.isEmpty
        if timeless, now2() - lastTimeSent > 2 { sendTime() }
        powerKnown = true
        usbPowered = packet.usbPowered
        boardGating = packet.gating
        if !timeless { noteListening(packet) }
        if let sound = packet.sound, viewingLevel {
            if !micOff { soundHistory.append(SoundSample(time: Date(), sound: sound, open: packet.gateOpen)) }
            if soundHistory.count > 200 { soundHistory.removeFirst(soundHistory.count - 200) }
        } else if (packet.sound != nil) != viewingLevel, now2() - lastLevelCommand > 2 {
            sendLevelViewing()
        }
        gateOpen = packet.gateOpen
        // The app's setting prevails (the band returns to active filtering after a reboot).
        let now = ProcessInfo.processInfo.systemUptime
        if packet.gating != wantsGate, now - lastGateUptime > 2, send(.setGate, session: wantsGate ? 1 : 0) {
            lastGateUptime = now
        }
        // In silence, the band listens even if it sends nothing.
        if packet.recording, packet.gating, !packet.gateOpen, !micOff { lastAudioUptime = now }
        charging = packet.charging
        batteryPercent = usbPowered ? nil : batteryReading
        if link != .ready, notifying {
            link = .ready
            noteSeen()
            WhaNotifications.cancel(.disconnected)
            pairingLost = false
            WhaNotifications.cancel(.unpaired)
            sendSensitivity()
            mtu = maxWrite + 3
        }
        boardRecording = packet.recording
        boardFull = packet.full
        boardFlashError = packet.flashError
        boardBacklog = Int(packet.backlog)
        if !packet.frames.isEmpty {
            lastFrameDate = BraceletProtocol.date(session: packet.session, index: packet.index &+ UInt32(packet.frames.count - 1))
            lastAudioUptime = ProcessInfo.processInfo.systemUptime
            speedWindow.frames += packet.frames.count
        }
        // Writing broken: neither written nor acknowledged, the band will resend.
        if !retryingWrites { perform { try session?.ingest(packet, now: Date()) } }
        reconcile(packet)
        if !retryingWrites { acknowledgeIfDue() }
        perform { try session?.closeIfIdle(now: Date()) }
        // Delayed sound received with the microphone off: acknowledge and close without waiting for the next message.
        if micOff, !packet.frames.isEmpty { scheduleSettle() }
        diagnose()
        periodicWork()
    }
}

enum DowntimeStore {
    static let url = URL.applicationSupportDirectory.appendingPathComponent("downtime.json")
}

private enum BatteryHistoryFile {
    static let url = URL.applicationSupportDirectory.appendingPathComponent("battery-cycles.json")

    static func load() -> BatteryLog {
        (try? JSONDecoder().decode(BatteryLog.self, from: Data(contentsOf: url))) ?? BatteryLog()
    }

    static func save(_ log: BatteryLog) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Readable in the background, screen locked.
        try? JSONEncoder().encode(log).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

#if DEBUG
// MARK: - Simulated band (DEBUG only)
//
// Launch: `-simBand <file>`. The file receives commands, one per line; the app writes `<file>.ack`
// (JSON: lines processed and a few counters). The commands build the same bytes as the firmware
// (AUDIO, EVENTS, battery) and give them to `receiveAudio` / `receiveEvents` / `receiveBattery`, which real
// Bluetooth also calls: the reports (telemetry, segments, listening) therefore run with the real code.
// Nothing is faked on the network side: only `offline on` diverts requests to a closed local port.

struct SimulatedBand {
    var bluetoothOn = true
    var session: UInt32 = 0
    var sequence: UInt32 = 0
    var index: UInt32 = 0
    var state: BoardState = .listening
    var pauseEnd: Date?
    var usb = false, charging = false, full = false, flashError = false
    var backlog: UInt32 = 0
    var battery = 80
    var markerID: UInt32 = 0
    var next = 0
    var processed = 0
    var path: String?
    var lastAck = ""
    var savedToken: String?
    var starts = 0, stops = 0
    /// Frozen log: the app "no longer runs" (see `wait`).
    var frozen = false

    /// Real Opus frames (300 Hz tone, 20 ms, 16 kHz), played in a loop.
    static let frames: [Data] = [
        Data(base64Encoded: "SJlJ0k/lgSMm3NZao1s0HTy2ViC/odAGCGlx35/ZnujgzjqcIM6gmPXdKg==")!,
        Data(base64Encoded: "SJlJ0k/lgSMm3tiHS1kwbjTrwdPpwfbDeEcLEY8K3YmBUWkCE7t+iFw9zYA=")!,
        Data(base64Encoded: "SJlJ0lPEa8+g+CYNtvonvps11nKv2wC9/1JSglj1GimMiXcuOk2USg6lqm2/vDA=")!,
        Data(base64Encoded: "SJlJ0k/lgSMm96vjNDbdtkaSgtKCrFz94biK5UZ242XL/3q8bQJDlNFre8A=")!,
        Data(base64Encoded: "SJlJ0k/lgSMm933vZ5zgrk4iDvM4a0J5nv8KHSSRAGm46DrsneiYcijhV7A=")!,
        Data(base64Encoded: "SJlJ0lPEa8+g7q8MUnPCaTBqe/9wuIlgcFP7dglb/4m00Q0l/JsORELZgA==")!,
        Data(base64Encoded: "SJlJ0lPEa8rQmxasARFoqzhHPVBznVDF7H5sfqUykQGgl38+AoqtYA==")!,
        Data(base64Encoded: "SJlJ0k/ld/owGAmQgTGg3DCa53A2DvzdMIQaFRqo3miWT+EL+klvaA==")!,
        Data(base64Encoded: "SJlJ0k/leAGHbOs2Qn6osmqJmuf427cK2xWfQgpZK5UP4Ju+9CnxH/vliA==")!,
        Data(base64Encoded: "SJlJ0k/leH7b1MPAQWjFsBxdJUxnQfk3oMKrmJFw4drEtUm4IfB6")!,
        Data(base64Encoded: "SJlJ0k/ld/ov83wPR7ewpmcqwrOMRyd5INfBXc9XmtA=")!,
        Data(base64Encoded: "SJlJ0lPEa8+g6H7J86dPRrZEEQ8yVYr1rpCvSFs=")!,
        Data(base64Encoded: "SJlJ0lbYDla8oGFHnPwW4Vpzt/ToZnQ4YGXPgA==")!,
        Data(base64Encoded: "SJlJ0lPEa8qGaKHXoOW2sYbLhqaOmaZNmvMQkA==")!,
        Data(base64Encoded: "SJlJ0lPEazW233PdXlvwa1+WAPny2kgaQGa3kAuDNElIbFg87nXWIkTLSt9q/EX0IIiI5xbNKQ==")!,
        Data(base64Encoded: "uA9TCFmhxy2Ny8XPwNBciryJwFHFOdzDwet3RK+zG19oQA8f4gmxZqyBxpvMR34Y4fpD8/tevsAyEo2NLJioRuxP4/oy/FzYBw==")!,
        Data(base64Encoded: "uA76nQZTmxA2QUHNlXce4+UCGe3bkelqoUGBPCnQrwrPpsgnID3izVkDjTeYjvwxw/SH5/a9fYBkJRsaWTFQjdifx2KMlOggHQ==")!,
        Data(base64Encoded: "uA76nQVf7C341687eekKstRLuMU/+ouJEyZBp96eYJmjf3HCp73izVkDjTeYjvwxw/SH5/a9fYBkJRsaWTFQjdifx+CIlOkgHg==")!,
        Data(base64Encoded: "uA76nQZTmxA2QUHNlXce4+V9p2NCKmXnRhDBcXywRnGPysgioj94szNoLGm8xHfhjh+VekPa9fYBj5o3zqkxUI3Yn8dijJTpIB4=")!,
        Data(base64Encoded: "uA76nQeZM8JmzpgrSJ1AD8D2Mpgwl52xQAZDHKVDUTBBKlNtzH+6EImbQWNCdYjvwxw/KvSHtevrlR80b51SYqEaFT+OBQyU6CAe")!,
        Data(base64Encoded: "uA76nQVf7C341687eekKrxM1QAgGqUM8xrqP88LIodtOYavdvC90IRM2gsabzEdfhjh+VekO6+vsAx80b51SYqEaFT+PwQiU6SAe")!,
        Data(base64Encoded: "uA76nQZTmxA2QUHNlXb5osWJokx0e7zjO08LpVjHyP0ALHmTyfPuhCJm0F1fbzApX4Y4flXpD2vX1yo+cAedXbSqJCp/HYoZKdJAXg==")!,
        Data(base64Encoded: "uA76nQVf7C341687eehkdjsHS34lE/88dhy+gtaaW/LQ2KS06cb+6EImbQXV8TrApX4Yvvyr0h3X19cqoLAFEr20qiQqfx+KESnSQB4=")!,
        Data(base64Encoded: "uA76nQZTmxA2QUHNlXb5osWK96vF1Hoj9QqLMlRcSjo1XsDz3YlffO5CEXzRq+J1gUr8McMJV6Q7r6+uVHzgCiVkxUI0Kn8dghkp0EBe")!,
        Data(base64Encoded: "uA76nQeZM8JmzpgrSJ1OGgeXSGOu/5ZzyQiWBBOVFWopuQqaIPSGaiYFzuaG+6L5V8TrdXKEmfhhKvSHdfX1yqgsAUSsmKhGSDgUMinSQF4=")!,
        Data(base64Encoded: "uA76nQVf7C341687eelDToc5igQbm7JRUNMO8g8Byiub4C1z0jBJRlydzuZc5AOjV8TrdXKEmfHhGK2xdcdV9agr2USsmJVEbbcUIynQQB4=")!,
        Data(base64Encoded: "uA76nQZTmxA2QUHNlXcISu6uTGKlJW2dcsm5HI1YyJEW8n/KgauUschCXJ3O45Ul3zRnDjKC6uUJM/DCVekOxI6usyv3s7UJMVCMkHMEMinSQF4=")!,
        Data(base64Encoded: "uA76nQZTmxA2QUHNlXcISuwoTQBOI9f4RBoSUdA6gFKlOfL+mvFN5gmvY4uFJDBzTlSXjyZecOMoLq5WJQt9jHETEtliilfvZRKyNu6gpOYoRFOgkB4=")!,
        Data(base64Encoded: "uA76nQVf7C341687eeh9nD7thG+pXP3VodDeLKEaJy8H5/egzoCK3+QcqhFiv7sxq4mPLTHky84cZQNxXrEoW+xlwAs9suQMr97O1D7EIRik/ihmU6SQXg==")!,
        Data(base64Encoded: "uA76nQeZM8JmzpgrSJ0UpXktdgO1zU/AX4NL0Fcj5fLTra39F+4SfHQ8Mj6njIch1LugBmGl5jyZesWm39bivZhHRZ2McAHclSTQxLeVbOx9igyES8AQyKOgkF4=")!,
    ]
}

extension BraceletManager {
    func startSimulatedBand() {
        guard let path = DebugOptions.value(after: "-simBand") else { return }
        sim.path = path
        simTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollSimulatedBand() }
        }
    }

    private func pollSimulatedBand() {
        guard let path = sim.path else { return }
        if let text = try? String(contentsOfFile: path, encoding: .utf8) {
            let lines = text.split(separator: "\n").map(String.init)
            while sim.processed < lines.count {
                let line = lines[sim.processed]
                sim.processed += 1
                run(line)
            }
        }
        writeAck()
    }

    private func writeAck() {
        guard let path = sim.path else { return }
        let all = (try? store?.segmentURLs()) ?? []
        let closed = uploader.closedSegments()
        let linkName: String
        switch link {
        case .ready: linkName = "ready"
        case .bluetoothUnavailable: linkName = "bluetooth_off"
        default: linkName = "away"
        }
        let info: [String: Any] = [
            "done": sim.processed, "link": linkName, "intent": intent.rawValue,
            "state": boardState.map { "\($0)" } ?? "none", "battery": batteryPercent ?? -1,
            "telemetryQueue": telemetry.debugQueueCount, "segments": all.count,
            "unsent": closed.filter { !UploadMarker.isSent($0) }.count, "sent": closed.filter { UploadMarker.isSent($0) }.count,
            "uploadFailure": uploader.failure, "markersPending": uploader.markers?.pending().count ?? -1,
            "startsSent": sim.starts, "stopsSent": sim.stops, "userStopped": UserDefaults.standard.bool(forKey: "recordingStoppedByUser"),
            "downtime": downtime.entries.map { "\($0.cause.rawValue)\($0.end == nil ? "*" : "")" }.joined(separator: ","),
            "listeningUnreported": reportedBehind, "session": Int(currentSession), "account": JournalAuth.account,
            "notices": WhaNotifications.posted.joined(separator: ","),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: info, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8), text != sim.lastAck else { return }
        sim.lastAck = text
        try? text.write(toFile: path + ".ack", atomically: true, encoding: .utf8)
    }

    private var reportedBehind: Int {
        let listened = ledger.listened(at: now2())
        return listened.filter { $0.value > reported[$0.key] ?? 0 }.count
    }

    private func run(_ line: String) {
        let w = line.split(separator: " ").map(String.init)
        guard let command = w.first else { return }
        let n = w.count > 1 ? Int(w[1]) : nil
        switch command {
        case "connect": simConnect()
        case "reconnect": simStatus()
        case "drop":
            // Like `didDisconnectPeripheral`.
            linkLost()
            diagnose()
        case "btoff": simBluetooth(on: false)
        case "bton": simBluetooth(on: true)
        case "state":
            sim.state = BoardState(simName: w.count > 1 ? w[1] : "listening")
            sim.pauseEnd = sim.state == .paused ? Date().addingTimeInterval(Double(w.count > 2 ? Int(w[2]) ?? 1800 : 1800)) : nil
            simStatus()
        case "battery": sim.battery = n ?? 80; simStatus()
        case "usb": sim.usb = n == 1; simStatus()
        case "charging": sim.charging = n == 1; simStatus()
        case "full": sim.full = n == 1; simStatus()
        case "flasherror": sim.flashError = n == 1; simStatus()
        case "backlog": sim.backlog = UInt32(n ?? 0); simStatus()
        case "audio": simAudio(frames: n ?? 100)
        case "gap": sim.sequence &+= UInt32(n ?? 10)
        case "marker": simMarker()
        case "close": closeUpSegment()
        case "flush": simFlush()
        case "offline": Uploader.simOffline = w.count > 1 && w[1] == "on"
        case "badtoken":
            sim.savedToken = WhaKeychain.read()
            WhaKeychain.write("refused-token-" + String(repeating: "x", count: 30))
        case "goodtoken": if let token = sim.savedToken { WhaKeychain.write(token) }
        case "pause": _ = pauseBand(seconds: UInt32(n ?? 1800))
        case "stop": stopByUser()
        case "resume": resumeByUser()
        case "reboot":
            // Board rebooted: no more session, no more recording, until the app has sent START.
            sim.state = .off
            sim.session = 0x8000_0001
            sim.backlog = 0
            simStatus()
        case "wait":
            // The app has been "stopped" for N s: relaunch it with a new command file.
            downtime.shiftForTest(seconds: Double(n ?? 60))
            sim.frozen = true
            saveDowntime(force: true)
        case "telemetry":
            UserDefaults.standard.set(n == 1, forKey: TelemetryReporter.consentKey)
        default: NSLog("simBand: unknown command %@", line)
        }
    }

    // MARK: Firmware bytes

    private func le(_ v: UInt32, _ bytes: Int = 4) -> [UInt8] { (0..<bytes).map { UInt8(truncatingIfNeeded: v >> UInt32(8 * $0)) } }

    private func audioMessage(frames: [Data]) -> Data {
        var flags: UInt8 = 0
        if sim.state != .off { flags |= 1 }
        if sim.full { flags |= 2 }
        if sim.flashError { flags |= 4 }
        if sim.usb { flags |= 8 }
        if sim.charging { flags |= 16 }
        if !frames.isEmpty { flags |= 32 }
        if skipSilence { flags |= 64 }
        var d = Data(le(sim.session) + le(sim.sequence) + le(sim.index))
        d.append(contentsOf: [flags, UInt8(frames.count)] + le(900, 2) + le(0, 2) + le(0, 2) + le(sim.backlog))
        for f in frames { d.append(UInt8(f.count)); d.append(f) }
        return d
    }

    private func eventsMessage(marker: (id: UInt32, session: UInt32, index: UInt32)? = nil) -> Data {
        let remaining = UInt32(max(sim.pauseEnd?.timeIntervalSinceNow ?? 0, 0))
        var d = Data([1, sim.state.rawValue] + le(remaining, 2) + le(0) + [marker == nil ? 0 : 1])
        if let marker { d.append(contentsOf: le(marker.id) + le(marker.session) + le(marker.index)) }
        return d
    }

    /// The order of a real subscription: EVENTS, battery, a status message, then EVENTS read again (new session).
    func simStatus() {
        if sim.session == 0 { sim.session = currentSession }
        simulated = true
        receiveEvents(eventsMessage())
        receiveBattery(Data([UInt8(sim.battery)]))
        receiveAudio(audioMessage(frames: []), notifying: true, maxWrite: 182)
        receiveEvents(eventsMessage())
    }

    private func simConnect() {
        simulated = true
        let defaults = UserDefaults.standard
        if knownDevice == nil {
            // Like `select(_:)`, without scanning.
            let id = UUID()
            knownDevice = id
            defaults.set(id.uuidString, forKey: "braceletIdentifier")
            beginNewSession()
            setIntent(.recording)
        } else if intent != .recording, !UserDefaults.standard.bool(forKey: "recordingStoppedByUser") {
            setIntent(.recording)
        }
        sim.session = currentSession
        link = .discovering
        simStatus()
    }

    private func simBluetooth(on: Bool) {
        sim.bluetoothOn = on
        centralStateChanged(on ? .poweredOn : .poweredOff)
        // Like `connect(p)` after being powered back on.
        if on, knownDevice != nil, link == .idle { link = .connecting }
    }

    private func simAudio(frames count: Int) {
        // The position advances with the clock: time without frames is silence skipped by the band.
        let wall = UInt32(max(Date().timeIntervalSince1970 - Double(sim.session), 0) / BraceletProtocol.frameDurationSeconds)
        if wall > sim.index { sim.index = wall }
        var left = count
        while left > 0 {
            let k = min(left, 8)
            let batch = (0..<k).map { SimulatedBand.frames[(sim.next + $0) % SimulatedBand.frames.count] }
            sim.next += k
            sim.backlog = sim.backlog > UInt32(k) ? sim.backlog - UInt32(k) : 0
            receiveAudio(audioMessage(frames: batch), notifying: true, maxWrite: 182)
            sim.sequence &+= UInt32(k)
            sim.index &+= UInt32(k)
            left -= k
        }
    }

    /// A double tap: the band shows it in EVENTS until the app acknowledges it.
    private func simMarker() {
        sim.markerID += 1
        let wall = UInt32(max(Date().timeIntervalSince1970 - Double(sim.session), 0) / BraceletProtocol.frameDurationSeconds)
        receiveEvents(eventsMessage(marker: (sim.markerID, sim.session, max(wall, sim.index))))
    }

    /// What the app does every 30 s or when a segment closes, done right away.
    private func simFlush() {
        reportListeningIfNeeded()
        uploader.sweep()
        diagnose()
        telemetry.debugFlush()
    }

    /// What the band does when the app writes to it: START opens the session (unless the board does not record), STOP closes it.
    func simulatedCommand(_ command: BraceletProtocol.Command, session id: UInt32) -> Bool {
        guard link == .ready else { return false }
        switch command {
        case .start:
            sim.starts += 1
            sim.session = id
            sim.state = .listening
            DispatchQueue.main.async { [weak self] in self?.simStatus() }
        case .stop:
            sim.stops += 1
            sim.state = .off
            DispatchQueue.main.async { [weak self] in self?.simStatus() }
        default: break
        }
        return true
    }

    /// The app's Pause button (command 10): the band answers through EVENTS.
    func simulatedPause(seconds: UInt32) -> Bool {
        guard link == .ready else { return false }
        pauseWatch.appAsked(seconds: seconds)
        sim.state = seconds == 0 ? .listening : .paused
        sim.pauseEnd = seconds == 0 ? nil : Date().addingTimeInterval(Double(seconds))
        if seconds == 0 { WhaNotifications.cancel(.paused(until: .distantPast)) }
        simStatus()
        return true
    }
}

private extension BoardState {
    init(simName: String) {
        switch simName {
        case "still": self = .still
        case "paused": self = .paused
        case "off": self = .off
        default: self = .listening
        }
    }
}
#endif
