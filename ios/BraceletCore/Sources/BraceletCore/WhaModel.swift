import Foundation

/// What the wha. screens say, decided here so that it can be tested.

public enum WhaText {
    /// "9 h left" → 9 h, 1 h 30, 24 min.
    public static func span(_ seconds: TimeInterval) -> String {
        let minutes = max(Int((seconds / 60).rounded()), 0)
        if minutes < 60 { return "\(minutes) min" }
        let h = minutes / 60, m = minutes % 60
        if m == 0 { return "\(h) h" }
        return "\(h) h \(String(format: "%02d", m))"
    }

    /// "9 h 12 min".
    public static func worn(_ seconds: TimeInterval) -> String {
        let minutes = max(Int(seconds / 60), 0)
        if minutes < 60 { return "\(minutes) min" }
        return "\(minutes / 60) h \(minutes % 60) min"
    }

    /// Remaining minutes, rounded up: "24 min left".
    public static func minutesLeft(until end: Date, now: Date) -> Int {
        max(Int((end.timeIntervalSince(now) / 60).rounded(.up)), 0)
    }

    private static func formatter(_ format: String, _ zone: TimeZone) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = zone
        f.dateFormat = format
        return f
    }

    /// "16:40", "yesterday 16:40", "Fri 16:40", "28 Nov".
    public static func taskTime(_ date: Date, now: Date, zone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        switch days {
        case ...0: return clock(date, zone: zone)
        case 1: return "yesterday " + clock(date, zone: zone)
        case 2...6: return shortWeekday(date, zone: zone) + " " + clock(date, zone: zone)
        default: return formatter("d MMM", zone).string(from: date)
        }
    }

    public static func clock(_ date: Date, zone: TimeZone = .current) -> String { formatter("HH:mm", zone).string(from: date) }
    public static func weekday(_ date: Date, zone: TimeZone = .current) -> String { formatter("EEEE", zone).string(from: date) }
    public static func shortWeekday(_ date: Date, zone: TimeZone = .current) -> String { formatter("EEE", zone).string(from: date) }
    public static func dayNumber(_ date: Date, zone: TimeZone = .current) -> String { formatter("d", zone).string(from: date) }
    public static func spokenDay(_ date: Date, zone: TimeZone = .current) -> String { formatter("EEEE d MMMM", zone).string(from: date) }

    /// "December", or "December 2027" outside the current year.
    public static func month(_ date: Date, today: Date, zone: TimeZone = .current) -> String {
        let year = formatter("yyyy", zone)
        return formatter(year.string(from: date) == year.string(from: today) ? "MMMM" : "MMMM yyyy", zone).string(from: date)
    }
}

/// The band's state as shown under the title.
public enum BandCondition: Equatable {
    case notPaired
    case pairingLost
    case bluetoothOff
    case notConnected(lastSeen: Date?)
    case stopped
    case paused(until: Date)
    case charging(percent: Int?)
    case music(device: String?)
    case resting
    case full
    case offline
    case low(percent: Int, remaining: TimeInterval?)
    case listening

    public struct Input: Equatable {
        public var paired = true
        public var bluetoothOn = true
        public var connected = true
        public var wantsRecording = true
        public var pauseUntil: Date?
        public var charging = false
        public var musicDevice: String?
        public var musicHeld = false
        public var still = false
        public var storageFull = false
        public var online = true
        public var percent: Int?
        public var remaining: TimeInterval?
        public var lastSeen: Date?
        /// The band no longer recognises this iPhone: it does not record.
        public var pairingLost = false
        public init() {}
    }

    public static let lowThreshold = 15

    /// Most important first: what prevents listening, then what deserves attention.
    public static func current(_ i: Input, now: Date) -> BandCondition {
        if !i.paired { return .notPaired }
        if i.pairingLost && !i.connected { return .pairingLost }
        // The end of a pause is set by the band: it stays true when out of range.
        if let end = i.pauseUntil, end > now { return .paused(until: end) }
        if !i.bluetoothOn { return .bluetoothOff }
        if !i.connected { return .notConnected(lastSeen: i.lastSeen) }
        if i.charging { return .charging(percent: i.percent) }
        if !i.wantsRecording { return .stopped }
        if i.musicHeld { return .music(device: i.musicDevice) }
        if i.still { return .resting }
        if i.storageFull { return .full }
        if !i.online { return .offline }
        if let p = i.percent, p <= lowThreshold { return .low(percent: p, remaining: i.remaining) }
        return .listening
    }

    public func title(now: Date) -> String {
        switch self {
        case .notPaired: return "No band paired"
        case .pairingLost: return "Not recording · pairing lost"
        case .bluetoothOff: return "Bluetooth is off"
        case .notConnected: return "Band not connected"
        case .stopped: return "Stopped"
        case .paused(let end): return "Paused · \(WhaText.minutesLeft(until: end, now: now)) min left"
        case .charging(let p): return p.map { "Charging · \($0)%" } ?? "Charging"
        case .music: return "Paused for the music?"
        case .resting: return "Resting · band is still"
        case .full: return "Band memory full"
        case .offline: return "Listening · phone offline"
        case .low(let p, _): return "Listening · \(p)%"
        case .listening: return "Listening"
        }
    }

    /// The text that opens on tap; nil if there is nothing to add.
    public func detail(zone: TimeZone = .current) -> String? {
        switch self {
        case .notPaired: return "Pair your band from the home screen."
        case .pairingLost: return "Your band no longer knows this iPhone."
        case .bluetoothOff: return "Turn it on so your band can connect."
        case .notConnected(let seen): return seen.map { "Last seen at \(WhaText.clock($0, zone: zone))." } ?? "Bring it closer to your phone."
        case .stopped: return "You stopped it. Tap Resume to listen again."
        case .paused: return nil
        case .charging: return "It listens again once unplugged."
        case .music(let device): return device.map { "Playing on \($0)." } ?? "Music is playing on a speaker."
        case .resting: return "Pick it up to resume."
        case .full: return "Still listening: the oldest sound is replaced."
        case .offline: return "Your list updates once you are online."
        case .low: return "Charge it soon."
        case .listening: return nil
        }
    }

    public var isPaused: Bool { if case .paused = self { return true } else { return false } }
    /// Full dot (listening) or dimmed.
    public var isActive: Bool {
        switch self {
        case .listening, .low, .offline: return true
        default: return false
        }
    }
}

public struct Todo: Identifiable, Equatable, Hashable {
    public var id: String
    public var text: String

    /// The following fields are only known for a server task (`GET today`).
    public var serverID: String?
    public var kind: TaskKind?
    public var quote: String?
    public var time: Date?

    public init(_ task: DailyTask) {
        text = task.text.trimmingCharacters(in: .whitespacesAndNewlines)
        id = "today|" + task.id
        serverID = task.id
        kind = task.kind
        let heard = task.quote?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        quote = heard.isEmpty ? nil : heard
        time = task.time
    }

    public static func list(_ daily: DailyList, hidden: Set<String>) -> [Todo] {
        var seen = hidden
        return Array(daily.tasks.map { Todo($0) }.filter { !$0.text.isEmpty && seen.insert($0.id).inserted }
            .prefix(DailyList.maxTasks))
    }

    /// "PREPARE · yesterday 16:40".
    public func tag(now: Date, zone: TimeZone = .current) -> String {
        let label: String
        switch kind {
        case .action: label = "ACTION"
        case .prepare: label = "PREPARE"
        case nil: label = "TO DO"
        }
        guard let time else { return label }
        return label + " · " + WhaText.taskTime(time, now: now, zone: zone)
    }

    /// A task is the same from one refresh to the next if its text and its day are.
    public init(day: String, text: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        self.text = clean
        id = day + "|" + clean.lowercased()
    }

    public static func list(day: String, tasks: [String], hidden: Set<String>) -> [Todo] {
        var seen = hidden
        return tasks.map { Todo(day: day, text: $0) }.filter { !$0.text.isEmpty && seen.insert($0.id).inserted }
    }
}

/// What the user dismissed (✕) or sent (↗), kept on the iPhone.
public struct TodoMemory {
    private let defaults: UserDefaults
    private let key: String
    private static let limit = 500

    public init(defaults: UserDefaults = .standard, key: String = "whaHiddenTodos") {
        self.defaults = defaults
        self.key = key
    }

    public var hidden: Set<String> { Set(defaults.stringArray(forKey: key) ?? []) }

    public func hide(_ id: String) {
        var list = defaults.stringArray(forKey: key) ?? []
        guard !list.contains(id) else { return }
        list.append(id)
        defaults.set(Array(list.suffix(Self.limit)), forKey: key)
    }

    public func restore(_ id: String) {
        defaults.set((defaults.stringArray(forKey: key) ?? []).filter { $0 != id }, forKey: key)
    }

    public func clear() { defaults.removeObject(forKey: key) }
}

public enum DayPeriod: String, CaseIterable {
    case morning = "Morning", afternoon = "Afternoon", evening = "Evening"

    public static func of(_ date: Date, zone: TimeZone) -> DayPeriod {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let hour = calendar.component(.hour, from: date)
        return hour < 12 ? .morning : hour < 18 ? .afternoon : .evening
    }

    /// The non-empty periods, in the order of the day, items oldest to newest.
    public static func group<T>(_ items: [T], zone: TimeZone, date: (T) -> Date) -> [(period: DayPeriod, items: [T])] {
        let sorted = items.sorted { date($0) < date($1) }
        return allCases.compactMap { period in
            let part = sorted.filter { of(date($0), zone: zone) == period }
            return part.isEmpty ? nil : (period, part)
        }
    }
}

public enum DayStrip {
    /// In time order: `past` days before, today (at index `past`), then `future` days after. All at noon.
    public static func days(today: Date, past: Int, future: Int, zone: TimeZone) -> [Date] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let noon = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: today) ?? today
        return (-max(past, 0)...max(future, 0)).compactMap { calendar.date(byAdding: .day, value: $0, to: noon) }
    }
}

/// A day counts in the streak as soon as the band has listened.
public struct Streak: Equatable {
    public var current: Int
    public var best: Int

    /// - Parameter active: the days (yyyy-MM-dd) on which the band listened.
    public static func of(active: Set<String>, today: Date, zone: TimeZone) -> Streak {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let format = dayFormatter(zone)
        let dates = active.compactMap { format.date(from: $0) }.sorted()
        var best = 0, run = 0
        var previous: Date?
        for date in dates {
            let follows = previous.map { calendar.dateComponents([.day], from: $0, to: date).day == 1 } ?? false
            run = follows ? run + 1 : 1
            best = max(best, run)
            previous = date
        }
        var current = 0
        var cursor = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: today) ?? today
        // The current day has not broken the streak yet.
        if !active.contains(format.string(from: cursor)) { cursor = calendar.date(byAdding: .day, value: -1, to: cursor)! }
        while active.contains(format.string(from: cursor)) {
            current += 1
            cursor = calendar.date(byAdding: .day, value: -1, to: cursor)!
        }
        return Streak(current: current, best: max(best, current))
    }

    /// Monday to Sunday of today's week.
    public static func week(of today: Date, zone: TimeZone) -> [(date: Date, key: String)] {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = zone
        let monday = calendar.dateInterval(of: .weekOfYear, for: today)?.start ?? today
        let format = dayFormatter(zone)
        return (0..<7).compactMap { calendar.date(byAdding: .day, value: $0, to: monday) }
            .map { calendar.date(bySettingHour: 12, minute: 0, second: 0, of: $0) ?? $0 }
            .map { ($0, format.string(from: $0)) }
    }

    public static func dayFormatter(_ zone: TimeZone) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = zone
        f.dateFormat = "yyyy-MM-dd"
        return f
    }

    /// Top of the chart axis, in hours: 3 as designed, more if necessary.
    public static func axisHours(maxSeconds: Double) -> Int { max(3, Int((maxSeconds / 3600).rounded(.up))) }
}

/// What to do so that the band records, based on its last message. Recording is the
/// normal state: there is no button and no "stopped" state while a band is paired.
public enum KeepRecording: Equatable {
    case nothing
    /// The band opened its own session (reboot, unplugging): the app takes it over.
    case adopt(UInt32)
    /// It is not recording: START, in the app's current session or in a new one.
    case start(newSession: Bool)

    public static func next(recording: Bool, status: Bool, charging: Bool, session: UInt32,
                            current: UInt32, confirmed: Bool, stoppedByApp: Bool, now: Date) -> KeepRecording {
        if recording {
            // Only a status message says which session is current: delayed sound carries old ones.
            guard status, !BraceletProtocol.isProvisional(session: session) else { return .nothing }
            if session == current { return stoppedByApp ? .start(newSession: true) : .nothing }
            return .adopt(session)
        }
        if charging { return .nothing }
        // A session already seen running, stopped, or old must not be used to date new sound.
        return .start(newSession: confirmed || stoppedByApp || now.timeIntervalSince1970 - Double(current) > 60)
    }
}

/// Notifications.
public enum WhaNotice: Equatable {
    case momentSent(time: Date)
    case paused(until: Date)
    case momentQueued
    case bluetoothOff
    case disconnected
    case lowBattery(percent: Int)
    /// The app has had no news for a long time: closed, or band far away.
    case silent
    /// The band has forgotten this iPhone.
    case unpaired
    /// A pause started by taps, ended by a second triple tap.
    case resumed
    /// Any other reason why nothing is recorded (or arrives): one at a time.
    case notRecording(DowntimeCause)
    case music
    case notSending

    public var identifier: String {
        switch self {
        case .momentSent: return "wha-moment-sent"
        case .paused: return "bracelet-pause"
        case .momentQueued: return "wha-moment-queued"
        case .bluetoothOff: return "wha-bluetooth"
        case .disconnected: return "wha-disconnected"
        case .lowBattery: return "wha-battery"
        case .silent: return "wha-silent"
        case .unpaired: return "wha-unpaired"
        case .resumed: return "wha-resumed"
        case .notRecording, .music, .notSending: return "wha-why"
        }
    }

    public var title: String {
        switch self {
        case .momentSent: return "Task sent to your agent"
        case .paused: return "Recording paused"
        case .momentQueued: return "Task not sent: no internet"
        case .bluetoothOff: return "Bluetooth is off"
        case .disconnected: return "Band disconnected"
        case .lowBattery(let p): return "Band battery low: \(p)%"
        case .silent: return "No news from your band"
        case .unpaired: return "Your band is not recording"
        case .resumed: return "Listening again"
        case .notRecording(let cause): return cause == .memoryFull ? "Band memory is full" : "Your band is not recording"
        case .music: return "Recording set aside: music"
        case .notSending: return "Your recordings are not arriving"
        }
    }

    public func body(zone: TimeZone = .current) -> String {
        switch self {
        // The text of the tasks only exists once the server has processed: only the time is known here.
        case .momentSent(let time): return "The moment you marked at \(WhaText.clock(time, zone: zone))."
        case .paused(let end): return "Starts again at \(WhaText.clock(end, zone: zone))."
        case .momentQueued: return "It will send once you’re online."
        case .bluetoothOff: return "Your band can’t connect."
        case .disconnected: return "Bring it closer to your phone."
        case .lowBattery: return "Charge it soon."
        case .silent: return "Open wha. so your recordings keep arriving."
        case .unpaired: return "It is no longer paired with this iPhone. Open wha. to pair it again."
        case .resumed: return "The pause is over."
        case .notRecording(let cause):
            switch cause {
            case .charging: return "It is on the charger. Unplug it to listen again."
            case .stoppedByUser: return "Recording is stopped. Open wha. to start it again."
            case .boardOff: return "The band is off. Open wha. to start it again."
            case .memoryFull: return "Keep your phone close: the oldest sound is being replaced."
            default: return "Open wha. to check your band."
            }
        case .music: return "Music is playing on a speaker, so this sound is not kept."
        case .notSending: return "Check your internet connection, then open wha."
        }
    }
}

/// A single battery alert per discharge.
public struct LowBatteryLatch: Equatable {
    public private(set) var announced: Bool
    public init(announced: Bool = false) { self.announced = announced }

    /// - Returns: true if the user should be warned now.
    public mutating func note(percent: Int?, onPower: Bool) -> Bool {
        if onPower || (percent ?? 0) >= 25 { announced = false; return false }
        guard let percent, percent <= BandCondition.lowThreshold, !announced else { return false }
        announced = true
        return true
    }
}

/// Pause requested from the app (command 10).
public enum AppPause {
    public static let step: TimeInterval = 30 * 60
    public static let maximum: TimeInterval = 4 * 3600

    /// "Pause for 30 minutes" then "+ 30 min": the total duration to send to the band.
    public static func seconds(extending end: Date?, now: Date) -> UInt32 {
        let left = max(end.map { $0.timeIntervalSince(now) } ?? 0, 0)
        return UInt32(min(left + step, maximum).rounded())
    }
}
