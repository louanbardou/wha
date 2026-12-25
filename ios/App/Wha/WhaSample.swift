// In a Release build, nothing from here is shown.
import BraceletCore
import Foundation
import UserNotifications

/// Sample content, for comparisons and UI tests. No network, no band.
///   -wha <screen>       welcome, signup, signin, pair, tap2, tap3, voiceintro, agent, computer, sent, voice,
///                       today, answer, band, streak, recordings, moment, privacy, account, help,
///                       notlistening, pairagain
///   -whaState <state>   listening (default), paused, low, music, resting, charging, disconnected,
///                       offline, empty, stopped, daytime
///   -museResult <name>  network, busy, error (default: received)
///   -deleteResult <name> network, error (default: deleted)
///   -recordings <set>        blocks (server overview + 2 failures), many (40 conversations + 6 failures, no overview)
///   -contactResult network   the "Contact us" message fails
///   -linkResult network      sending the install link fails
///   -subscription <state>    trial (default), active, canceling, ended, none, network
///   -developer yes           developer account
///   -voiceState <state>      notset, pending, checking, on, deleting, failed (default: never requested)
///   -voiceFailure <reason>   with failed: too_short, too_noisy, several_voices, music, gaps, failed
///   -voiceBand <state>       disconnected, charging, paused, backlog, noisy (default: ready)
///   -voiceHearing no         the band does not hear the voice
///   -voiceDrop yes           the band disconnects 5 s after the reading starts
///   -voiceSpeed <n>          reading and sending time goes n times faster
///   -voiceResult <name>      ready (default), slow, network, or a server failure reason
///   -voiceDelete network     the erasure is not confirmed
///   -agentKey set            an agent key already exists
///   -agentResult network     creating the key fails
///   -bandName <name>         name of the band
///   -today <state>           generated, updating, empty, never, down (default: route missing)
///   -profileResult network   the "About you" card is not saved; load: it cannot be read
enum WhaSample {
    static var screen: String? {
        #if DEBUG
        return DebugOptions.value(after: "-wha")
        #else
        return nil
        #endif
    }
    private static var state: String { DebugOptions.value(after: "-whaState") ?? "listening" }
    private static let paris = TimeZone(identifier: "Europe/Paris")!

    /// End of the sample pause; the buttons change it.
    @MainActor private static var pauseEnd: Date? = DebugOptions.value(after: "-whaState") == "paused"
        ? Date().addingTimeInterval(24 * 60 - 5) : nil
    @MainActor private static var opened = false

    @MainActor
    static func store() -> WhaStore? {
        guard let screen else { return nil }
        let suite = "whaSample"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let onboarding = ["welcome", "signup", "signin", "pair", "tap2", "tap3", "voiceintro", "agent", "computer", "sent"]
        if !onboarding.contains(screen) {
            defaults.set(true, forKey: "whaOnboarded")
            defaults.set("[Name]", forKey: "whaName")
            defaults.set("name@example.com", forKey: "whaEmail")
        }
        let store = WhaStore(source: WhaSampleSource(empty: state == "empty", daytime: state == "daytime"), sender: SampleMuseSender(),
                             defaults: defaults, isSample: true)
        if state == "offline" { store.setSampleOffline() }
        if DebugOptions.value(after: "-developer") == "yes" { store.setSampleDeveloper() }
        if let name = DebugOptions.value(after: "-bandName") { store.bandName = name }
        return store
    }

    static func membership(canceled: Bool? = nil) throws -> Membership? {
        let state = DebugOptions.value(after: "-subscription") ?? "trial"
        if state == "none" { return nil }
        if state == "network" { throw AccountError.offline }
        let end = WhaSampleSource.date(13, 0).addingTimeInterval(30 * 86400)
        let status = ["active": "active", "ended": "canceled"][state] ?? "trialing"
        return Membership(status: status, trialEnd: status == "trialing" ? end : nil, periodEnd: end,
                          canceling: canceled ?? (state == "canceling"), since: WhaSampleSource.date(13, 0))
    }

    static var contactFails: Bool { DebugOptions.value(after: "-contactResult") == "network" }
    static var linkFails: Bool { DebugOptions.value(after: "-linkResult") == "network" }

    @MainActor private static var asked = false

    /// The "answer" sample screen: the main screen with a question already asked.
    @MainActor
    static func openingQuestion() -> String? {
        guard screen == "answer", !asked else { return nil }
        asked = true
        return "What did I promise Sam?"
    }

    @MainActor
    static func face(now: Date) -> BandFace? {
        guard screen != nil else { return nil }
        var i = BandCondition.Input()
        i.percent = 68
        i.remaining = 9 * 3600
        i.pauseUntil = pauseEnd
        switch state {
        case "low": i.percent = 12; i.remaining = 90 * 60
        case "music": i.musicHeld = true; i.musicDevice = "Kitchen speaker"
        case "resting": i.still = true
        case "charging": i.charging = true; i.percent = 54; i.remaining = nil
        case "disconnected":
            i.connected = false
            i.lastSeen = Calendar.current.date(bySettingHour: 14, minute: 12, second: 0, of: now)
        case "offline": i.online = false
        case "stopped": i.wantsRecording = false
        case "unpaired": i.connected = false; i.pairingLost = true
        default: break
        }
        return BandFace(input: i, now: now)
    }

    @MainActor
    static func pause(_ seconds: UInt32) {
        pauseEnd = seconds == 0 ? nil : Date().addingTimeInterval(Double(seconds))
    }

    @MainActor
    static func open(in store: WhaStore) {
        guard !opened, let screen else { return }
        opened = true
        let steps: [String: [OnboardingStep]] = [
            "signup": [.signUp], "signin": [.signIn], "pair": [.signUp, .pair], "tap2": [.doubleTap],
            "tap3": [.doubleTap, .tripleTap], "voiceintro": [.voice], "agent": [.agent], "computer": [.computer], "sent": [.computer, .sent],
        ]
        let routes: [String: [WhaRoute]] = [
            "band": [.band], "streak": [.band, .streak],
            "recordings": [.band, .recordings],
            "moment": [.band, .recordings, .moment(WhaSampleSource.lunch, day: WhaSampleSource.date(13, 0))],
            "privacy": [.band, .privacy], "account": [.band, .account], "subscription": [.band, .subscription], "help": [.band, .help],
            "voice": [.band, .help, .voice], "about": [.band, .help, .about], "notlistening": [.band, .help, .notListening], "pairagain": [.band, .help, .notListening, .pairAgain],
        ]
        if let value = steps[screen] { store.onboarding = value }
        if let value = routes[screen] { store.path = value }
        if let name = DebugOptions.value(after: "-whaNotify") { notify(name) }
    }

    /// The notifications, without sound.
    private static func notify(_ name: String) {
        let end = Date().addingTimeInterval(30 * 60)
        let notices: [String: WhaNotice] = [
            "sent": .momentSent(time: Date()), "paused": .paused(until: end), "queued": .momentQueued,
            "bluetooth": .bluetoothOff, "disconnected": .disconnected,
            "silent": .silent, "unpaired": .unpaired, "charging": .notRecording(.charging),
            "stopped": .notRecording(.stoppedByUser), "off": .notRecording(.boardOff), "full": .notRecording(.memoryFull),
            "music": .music, "sending": .notSending, "resumed": .resumed, "battery": .lowBattery(percent: 14),
        ]
        guard let notice = notices[name] else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { granted, _ in
            if granted { WhaNotifications.post(notice, after: 1) }
        }
    }

    static func zone() -> TimeZone { paris }
}

/// The conversations, answers and figures of the samples. Deletions stay in memory.
final class WhaSampleSource: ConversationDataSource {
    private let empty: Bool
    @MainActor private var removed: Set<Int> = []

    /// Like the server during the day: no overview, details are loaded one by one.
    private let daytime: Bool

    init(empty: Bool = false, daytime: Bool = false) {
        self.empty = empty
        self.daytime = daytime
    }

    static func date(_ hour: Int, _ minute: Int, daysBack: Int = 0) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = WhaSample.zone()
        let day = calendar.date(from: DateComponents(year: 2026, month: 12, day: 5, hour: hour, minute: minute))!
        return calendar.date(byAdding: .day, value: -daysBack, to: day)!
    }

    private static func talk(_ id: Int, _ hour: Int, _ minute: Int, _ title: String, _ summary: String,
                             minutes: Int, detail: ConversationDetail) -> Conversation {
        Conversation(start: date(hour, minute), title: title, summary: summary, minutes: minutes, languages: ["EN"],
                     detail: detail, remoteID: id, hasRemoteDetail: false)
    }

    static let lunch = talk(3, 13, 0, "Lunch with Sam", "Send the photos, lunch on Thursday", minutes: 42,
                            detail: ConversationDetail(
                                summary: "Maya got into dance school. Sam wants the photos from June.",
                                tasks: ["Send Sam the photos", "Add lunch on Thursday"],
                                excerpts: ["Maya got into dance school!", "That is wonderful news.",
                                           "Can you send me the photos from June?",
                                           "Yes, I will send them. And let's do lunch again on Thursday."]))

    private static let all: [Conversation] = [
        talk(1, 8, 30, "Call with Mum", "Bring dessert on Sunday", minutes: 9,
             detail: ConversationDetail(summary: "Dinner on Sunday at 8 pm.", tasks: ["Bring dessert on Sunday"], excerpts: [])),
        talk(2, 10, 0, "Team meeting", "Prepare the quote by Friday", minutes: 31,
             detail: ConversationDetail(summary: "The quote is due on Friday.", tasks: ["Prepare the quote by Friday"], excerpts: [])),
        lunch,
        talk(4, 19, 30, "Dinner with Robin", "Book the restaurant for Saturday", minutes: 55,
             detail: ConversationDetail(summary: "A table for Saturday.", tasks: ["Book the restaurant for Saturday"], excerpts: [])),
    ]

    /// Sets for the Recordings screen: "blocks" or "many".
    private static let set = DebugOptions.value(after: "-recordings")

    private static func junk(_ id: Int, _ hour: Int, _ minute: Int, _ title: String, _ summary: String) -> Conversation {
        Conversation(start: date(hour, minute), title: title, summary: summary, minutes: 0, languages: ["EN"],
                     detail: nil, remoteID: id, hasRemoteDetail: false)
    }

    /// Transcription failures: the app must never show them.
    private static let failures: [Conversation] = [
        junk(200, 0, 0, "Unclear Input", "The provided content is too short to summarise."),
        junk(201, 0, 1, "Brief utterance", "A single word."),
        junk(202, 0, 5, "Insufficient Transcript", "The transcript contains only noise."),
        junk(203, 9, 20, "Short Exclamation", "An exclamation."),
        junk(204, 14, 2, "Conversation snippet", "Too short."),
        junk(205, 23, 50, "Unclear conversation", "No usable content."),
    ]

    private static let many: [Conversation] = {
        let topics = ["Coffee with Maya", "Launch plan", "Call with Mum", "Quote for the client", "Train tickets", "Dinner idea",
                      "Gym schedule", "Team standup", "Photos for Sam", "Birthday gift", "Flat visit", "Pitch day",
                      "Tax form", "Bike repair", "Book club", "Weekend trip", "Design review", "Groceries", "Doctor", "Holiday dates"]
        return (0..<40).map { i in
            let minute = 6 * 60 + i * 17 + (i / 5) * 40
            return Conversation(start: date(minute / 60, minute % 60), title: topics[i % 20] + (i < 20 ? "" : " (again)"),
                                summary: "Sample conversation \(i + 1).", minutes: 4 + i % 9, languages: ["EN"],
                                detail: nil, remoteID: 100 + i, hasRemoteDetail: false)
        }
    }()

    /// Everything the sample server returns for the day.
    private static var pool: [Conversation] {
        switch set {
        case "many": return (many + failures).sorted { $0.start < $1.start }
        case "blocks": return (all + failures).sorted { $0.start < $1.start }
        default: return all
        }
    }

    /// The overnight blocks, made of the remaining conversations.
    private static func blocks(_ left: [Conversation]) -> [OverviewBlock] {
        let day = ParisDay.string(from: date(12, 0))
        let plan: [(ids: [Int], period: String, subjects: [String], recap: String, tasks: [String])] = [
            ([1, 2], "Morning", ["Dessert for Sunday", "Mum", "quote due Friday"],
             "Dinner at Mum’s on Sunday at 8 pm, and the quote is due on Friday.",
             ["Bring dessert on Sunday", "Prepare the quote by Friday"]),
            ([3], "Midday", ["Lunch with Sam", "photos from June", "Maya’s dance school", "lunch on Thursday"],
             "Maya got into dance school; Sam wants the photos from June.", ["Send Sam the photos"]),
            ([4], "Evening", ["Dinner with Robin", "table for Saturday"], "A table for Saturday.", ["Book the restaurant for Saturday"]),
        ]
        return plan.compactMap { item in
            let members = left.filter { item.ids.contains($0.remoteID ?? -1) }
            guard let first = members.first, let last = members.last else { return nil }
            let start = first.start
            return OverviewBlock(period: item.period, title: item.subjects[0], start: start,
                                 end: last.start.addingTimeInterval(Double(last.minutes) * 60), recap: item.recap,
                                 subjects: item.subjects, tasks: item.tasks, conversations: members,
                                 startMs: Int(start.timeIntervalSince1970 * 1000), day: day)
        }
    }

    var canAsk: Bool { true }
    var hasSummaries: Bool { true }
    var note: String? { "sample data" }
    var today: Date { Self.date(21, 0) }
    var latestExchange: AskExchange? { nil }

    func ask(_ question: String, web: Bool) async throws -> AskExchange {
        try await Task.sleep(for: .seconds(question.hasPrefix("Slow") ? 30 : 0.4))
        if question.contains("demo") {
            return AskExchange(question: question, answer: "Friday at 10 am. It moved this morning.", sources: [])
        }
        if question.contains("Muse") {
            return AskExchange(question: question, answer: "Got it. I am preparing your message for Muse.", sources: [], agentTask: "t_sample")
        }
        return AskExchange(question: question, answer: "Lunch on Thursday, and the photos.",
                           sources: [Quote(when: "today at 13:00", text: "Lunch with Sam")])
    }

    func agentDelivery(_ task: String) async -> String? { "Sent to Muse.\n- Attachment: 12 KB" }

    func conversations(on day: Date) async -> [Conversation] { await report(on: day).conversations }

    func report(on day: Date) async -> DayReport {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = WhaSample.zone()
        guard !empty, calendar.isDate(day, inSameDayAs: today) else { return DayReport(conversations: []) }
        let gone = await MainActor.run { removed }
        let left = Self.pool.filter { !gone.contains($0.remoteID ?? 0) }
        if Self.set == "many" { return DayReport(conversations: left) }
        if Self.set == "blocks" { return DayReport(conversations: left, overview: Self.blocks(left)) }
        let tasks = ["Send Sam the photos", "Prepare the quote by Friday", "Dinner on Sunday, 8 pm"]
        let block = OverviewBlock(period: "Day", title: "Saturday", start: Self.date(8, 0), end: Self.date(20, 0),
                                  recap: "", subjects: [], tasks: left.isEmpty ? [] : tasks, conversations: left,
                                  startMs: Int(Self.date(8, 0).timeIntervalSince1970 * 1000),
                                  day: ParisDay.string(from: today))
        guard !daytime else {
            return DayReport(conversations: left.map { talk in
                var remote = talk
                remote.detail = nil
                remote.hasRemoteDetail = true
                return remote
            })
        }
        return DayReport(conversations: left, overview: [block])
    }

    @MainActor private var todayReads = 0
    @MainActor private var profileText = ""

    /// The server's list, sample.
    static func daily(updating: Bool = false) -> DailyList {
        func ms(_ date: Date) -> Double { date.timeIntervalSince1970 * 1000 }
        return DailyList(generatedAt: ms(date(10, 0)), updating: updating, lang: "en", tasks: [
            DailyTask(id: "t1", kind: .action, text: "Send Sam the photos from June",
                      quote: "Can you send me the photos from June?", timeMs: ms(date(13, 12))),
            DailyTask(id: "t2", kind: .prepare, text: "Prepare the pitch deck for pitch day",
                      quote: "We need the deck ready before pitch day, I can take the first draft.",
                      timeMs: ms(date(16, 40, daysBack: 1))),
            DailyTask(id: "t3", kind: .action, text: "Email the quote to the partner",
                      quote: "I will email you the quote.", timeMs: ms(date(10, 20))),
        ], questions: ["What did Sam ask me for?", "What is left to do before pitch day?", "What did we decide about the quote?"])
    }

    @MainActor
    func todayList() async -> TodayFetch {
        todayReads += 1
        switch DebugOptions.value(after: "-today") {
        case "generated": return .list(Self.daily())
        case "updating":
            // The new list arrives on the second read.
            guard todayReads == 1 else {
                var list = Self.daily()
                list.tasks.insert(DailyTask(id: "t0", text: "Book the room for Monday", quote: "Book the room."), at: 0)
                return .list(list)
            }
            return .list(Self.daily(updating: true))
        case "empty": return .list(DailyList(generatedAt: Self.date(10, 0).timeIntervalSince1970 * 1000))
        case "never": return .list(DailyList(generatedAt: nil))
        case "down": return .unreachable
        default: return .missing
        }
    }

    func sendFeedback(_ body: Data) async -> Int? { 200 }

    @MainActor
    func profile() async throws -> String {
        if DebugOptions.value(after: "-profileResult") == "load" { throw DeletionFailure.network }
        return profileText
    }

    @MainActor
    func saveProfile(_ text: String) async throws {
        if DebugOptions.value(after: "-profileResult") == "network" { throw DeletionFailure.network }
        profileText = text
    }

    /// Six days in a row up to today, and twelve in November.
    func history() async throws -> [DayUsage] {
        guard !empty else { return [] }
        let week: [Double] = [1.4, 2.3, 0.9, 2.7, 1.8, 2]
        var days = week.enumerated().map { index, hours in
            let listened = index == 5 ? 9 * 3600 + 12 * 60.0 : 8 * 3600.0
            return DayUsage(date: Self.date(12, 0, daysBack: 5 - index), receivedSeconds: hours * 5400,
                            speechSeconds: hours * 3600, elapsedSeconds: 86_400,
                            funnel: Funnel(listened: listened, sent: hours * 5400, kept: hours * 3600))
        }
        days += (0..<12).map { index in
            DayUsage(date: Self.date(12, 0, daysBack: 20 + index), receivedSeconds: 3600, speechSeconds: 1800,
                     elapsedSeconds: 86_400)
        }
        return days
    }

    func detail(id: Int) async throws -> ConversationDetail {
        guard let found = Self.all.first(where: { $0.remoteID == id })?.detail else { throw UnavailableConversationSource.Unavailable() }
        return found
    }

    @MainActor
    func delete(_ target: DeletionTarget) async throws -> Int {
        try await Task.sleep(for: .seconds(0.4))
        switch DebugOptions.value(after: "-deleteResult") {
        case "network": throw DeletionFailure.network
        case "error": throw DeletionFailure.status(500)
        default: break
        }
        let removal = Removal(target, blocks: Self.blocks(Self.pool).map { ($0.startMs, $0.conversations.compactMap(\.remoteID)) })
        let ids = Self.pool.compactMap(\.remoteID).filter { removal.hides(conversationID: $0) && !removed.contains($0) }
        removed.formUnion(ids)
        return ids.count
    }
}
