import BraceletCore
import SwiftUI

// Ask, Day and the conversation detail are driven by these models and by
// `ConversationDataSource`; `UnavailableConversationSource` is the placeholder when there is none.

struct Quote: Identifiable {
    let id = UUID()
    /// For example "Today · 11:42".
    var when: String
    var text: String
    /// Source found on the web: shown with a globe.
    var web = false
}

extension Quote {
    /// A source as the server returns it.
    init(timeParis: String, text: String, uncertain: Bool) {
        let webText = AskWeb.sourceText(text)
        // Unknown date ("0000-00-00…") for a web page: nothing more to show than "Web".
        let when = webText != nil && (timeParis.isEmpty || timeParis.hasPrefix("0000"))
            ? "Web" : String(timeParis.dropLast(3))
        self.init(when: when + (uncertain ? " · uncertain" : ""),
                  text: webText ?? "“\(text)”", web: webText != nil)
    }
}

struct AskExchange {
    var question: String
    /// Inline Markdown (bold only).
    var answer: String
    var sources: [Quote]
    /// Present when the request goes to the agent: its departure is followed.
    var agentTask: String? = nil
}

struct ConversationDetail {
    /// Inline Markdown (bold only).
    var summary: String
    var tasks: [String]
    /// Quotes in their original language, already punctuated.
    var excerpts: [String]
}

struct Conversation: Identifiable, Hashable {
    static func == (a: Conversation, b: Conversation) -> Bool { a.id == b.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    let id = UUID()
    var start: Date
    var title: String
    var summary: String
    var minutes: Int
    var languages: [String]
    var detail: ConversationDetail?
    /// Identifier on the server: the detail is then loaded on opening.
    var remoteID: Int?
    /// False for sample data: their identifier is only used for deletion.
    var hasRemoteDetail = true
    var canOpen: Bool { detail != nil || (remoteID != nil && hasRemoteDetail) }
    /// Identity of the row, the same from one refresh to the next (`id` changes with every reply).
    var rowKey: String { remoteID.map { DeletionTarget.conversations([$0]).key } ?? id.uuidString }
    var deletionTarget: DeletionTarget? { remoteID.map { .conversations([$0]) } }
}

struct HourActivity: Identifiable {
    var hour: Int
    var transcribedSeconds: Double
    var waitingSeconds: Double
    /// Audio sent by the band (after its sound gate).
    var receivedSeconds: Double = 0
    /// Clock time already elapsed in this hour.
    var elapsedSeconds: Double = 0
    var funnel = Funnel()
    /// Speech kept by FireRedVAD on the server.
    var speechSeconds: Double { transcribedSeconds + waitingSeconds }
    var id: Int { hour }
}

struct DayUsage: Identifiable {
    var date: Date
    var receivedSeconds: Double
    var speechSeconds: Double
    var elapsedSeconds: Double
    var funnel = Funnel()
    var id: Date { date }
}

/// Microphone listening → sent by the band → kept by FireRedVAD, on the same sound.
struct Funnel {
    var listened: Double = 0
    var sent: Double = 0
    var kept: Double = 0
    var isEmpty: Bool { listened == 0 && sent == 0 }
    static func + (a: Funnel, b: Funnel) -> Funnel {
        Funnel(listened: a.listened + b.listened, sent: a.sent + b.sent, kept: a.kept + b.kept)
    }
}

/// One block of the overview made overnight.
struct OverviewBlock: Identifiable {
    var period: String
    var title: String
    var start: Date
    var end: Date
    var recap: String
    var subjects: [String]
    var tasks: [String]
    var conversations: [Conversation]
    /// One per topic, in the same order; empty with an older server.
    var elements: [BlockElement] = []
    /// What else happened during the block.
    var context: [ContextLink] = []
    /// First names of the people in the related calls.
    var people: [String] = []
    /// 5 lines at most, covering all topics; empty with an older server.
    var points: [BlockPoint] = []
    /// The server's raw `start_ms` and the requested day: they identify the block to delete.
    var startMs: Int
    var day: String
    var id: Date { start }
    var deletionTarget: DeletionTarget { .block(date: day, startMs: startMs) }
}

struct DayReport {
    var conversations: [Conversation]
    /// Oldest first; empty until the night has passed.
    var overview: [OverviewBlock] = []
    var hours: [HourActivity] = []
    var waitingSeconds: Double = 0
    var transcribedUntil: Date?
    var failure: String?

    /// What this deletion removes.
    func removal(of target: DeletionTarget) -> Removal {
        Removal(target, blocks: overview.map { ($0.startMs, $0.conversations.compactMap(\.remoteID)) })
    }

    func removing(_ removal: Removal) -> DayReport {
        func kept(_ list: [Conversation]) -> [Conversation] {
            list.filter { !removal.hides(conversationID: $0.remoteID) }
        }
        var report = self
        report.conversations = kept(conversations)
        report.overview = overview.filter { !removal.hides(blockStartMs: $0.startMs) }.map { block in
            var block = block
            block.conversations = kept(block.conversations)
            return block
        }
        return report
    }
}

protocol ConversationDataSource {
    var canAsk: Bool { get }
    var hasSummaries: Bool { get }
    /// Appended to the Day subtitle, for example "sample data".
    var note: String? { get }
    /// The date the source considers to be today.
    var today: Date { get }
    var latestExchange: AskExchange? { get }
    /// `web` allows searching the internet for this question.
    func ask(_ question: String, web: Bool) async throws -> AskExchange
    /// The same question with its thread, and an identifier that allows stopping it.
    func ask(_ question: String, web: Bool, id: UUID, history: [AskThread.Turn]) async throws -> AskExchange
    func cancelAsk(_ id: UUID) async
    /// "Sent…" once the request has gone to the agent; nil while it is being prepared.
    func agentDelivery(_ task: String) async -> String?
    func conversations(on day: Date) async -> [Conversation]
    func report(on day: Date) async -> DayReport
    func history() async throws -> [DayUsage]
    func detail(id: Int) async throws -> ConversationDetail
    /// Only returns without error if the server confirmed. Returns the number of items deleted.
    func delete(_ target: DeletionTarget) async throws -> Int
    /// Tasks and questions of the day.
    func todayList() async -> TodayFetch
    /// Returns the HTTP code; nil if the server could not be reached.
    func sendFeedback(_ body: Data) async -> Int?
    func profile() async throws -> String
    func saveProfile(_ text: String) async throws
}

extension ConversationDataSource {
    func ask(_ question: String, web: Bool, id: UUID, history: [AskThread.Turn]) async throws -> AskExchange {
        try await ask(question, web: web)
    }
    func cancelAsk(_ id: UUID) async {}
    func agentDelivery(_ task: String) async -> String? { nil }
    func report(on day: Date) async -> DayReport { DayReport(conversations: await conversations(on: day)) }
    func history() async throws -> [DayUsage] { [] }
    func detail(id: Int) async throws -> ConversationDetail { throw UnavailableConversationSource.Unavailable() }
    func delete(_ target: DeletionTarget) async throws -> Int { throw DeletionFailure.network }
    func todayList() async -> TodayFetch { .missing }
    func sendFeedback(_ body: Data) async -> Int? { nil }
    func profile() async throws -> String { throw UnavailableConversationSource.Unavailable() }
    func saveProfile(_ text: String) async throws { throw UnavailableConversationSource.Unavailable() }
}

struct UnavailableConversationSource: ConversationDataSource {
    struct Unavailable: Error {}

    var canAsk: Bool { false }
    var hasSummaries: Bool { false }
    var note: String? { nil }
    var today: Date { Date() }
    var latestExchange: AskExchange? { nil }
    func ask(_ question: String, web: Bool) async throws -> AskExchange { throw Unavailable() }
    func conversations(on day: Date) async -> [Conversation] { [] }
}

/// The "M" checkbox of Ask: a send to the server, with no follow-up. Only returns without error if the server
/// confirmed reception.
protocol MuseSender {
    func send(clientID: String, request: String) async throws
}

struct MuseSendFailure: LocalizedError {
    /// nil: no reply, whether the server received the text is unknown.
    let status: Int?

    var errorDescription: String? {
        switch status {
        case nil: return "Failed: send not confirmed (network)."
        case 429: return "Failed: daily limit reached or server busy."
        case 401: return "Failed: the server refuses the key."
        case 403: return "Failed: no agent linked to this account."
        case let code?: return "Failed: server replied with code \(code)."
        }
    }
}

struct UnavailableMuseSender: MuseSender {
    func send(clientID: String, request: String) async throws { throw MuseSendFailure(status: nil) }
}

private struct MuseSenderKey: EnvironmentKey {
    static let defaultValue: any MuseSender = UnavailableMuseSender()
}

extension EnvironmentValues {
    var museSender: any MuseSender {
        get { self[MuseSenderKey.self] }
        set { self[MuseSenderKey.self] = newValue }
    }
}

private struct ConversationSourceKey: EnvironmentKey {
    static let defaultValue: any ConversationDataSource = UnavailableConversationSource()
}

extension EnvironmentValues {
    var conversationSource: any ConversationDataSource {
        get { self[ConversationSourceKey.self] }
        set { self[ConversationSourceKey.self] = newValue }
    }
}
