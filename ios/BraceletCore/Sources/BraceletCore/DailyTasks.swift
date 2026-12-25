import Foundation

/// Tasks and questions of the day.

public enum TaskKind: String, Codable, Equatable, Hashable, Sendable {
    /// Doable in one go.
    case action
    /// Plan, research, organisation, writing.
    case prepare
}

public struct DailyTask: Codable, Equatable, Sendable {
    public var id: String
    public var kind: TaskKind
    public var text: String
    /// The sentence that was heard.
    public var quote: String?
    public var timeMs: Double?

    private enum CodingKeys: String, CodingKey { case id, kind, text, quote, timeMs = "time_ms" }

    public init(id: String, kind: TaskKind = .action, text: String, quote: String? = nil, timeMs: Double? = nil) {
        self.id = id
        self.kind = kind
        self.text = text
        self.quote = quote
        self.timeMs = timeMs
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        text = try values.decode(String.self, forKey: .text)
        kind = (try? values.decode(TaskKind.self, forKey: .kind)) ?? .action
        quote = (try? values.decodeIfPresent(String.self, forKey: .quote)) ?? nil
        timeMs = (try? values.decodeIfPresent(Double.self, forKey: .timeMs)) ?? nil
    }

    public var time: Date? { timeMs.map { Date(timeIntervalSince1970: $0 / 1000) } }
}

/// Reply of `GET /bracelet/api/today`.
public struct DailyList: Codable, Equatable, Sendable {
    public static let maxTasks = 5
    /// nil: never generated.
    public var generatedAt: Double?
    /// The server is preparing a new list: read again a little later.
    public var updating: Bool
    public var lang: String?
    public var tasks: [DailyTask]
    public var questions: [String]

    private enum CodingKeys: String, CodingKey { case generatedAt = "generated_at", updating, lang, tasks, questions }

    public init(generatedAt: Double?, updating: Bool = false, lang: String? = nil, tasks: [DailyTask] = [], questions: [String] = []) {
        self.generatedAt = generatedAt
        self.updating = updating
        self.lang = lang
        self.tasks = tasks
        self.questions = questions
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        // The key must exist: some other JSON reply is not an empty list.
        guard values.contains(.generatedAt) else {
            throw DecodingError.keyNotFound(CodingKeys.generatedAt, .init(codingPath: [], debugDescription: "not a today list"))
        }
        generatedAt = try values.decodeIfPresent(Double.self, forKey: .generatedAt)
        updating = (try? values.decode(Bool.self, forKey: .updating)) ?? false
        lang = (try? values.decodeIfPresent(String.self, forKey: .lang)) ?? nil
        tasks = (try? values.decode(LossyArray<DailyTask>.self, forKey: .tasks))?.elements ?? []
        questions = (try? values.decode(LossyArray<String>.self, forKey: .questions))?.elements ?? []
    }

    public var isGenerated: Bool { generatedAt != nil }

    /// The server's questions (up to nine), otherwise the app's fixed sentences.
    public func questions(or fixed: [String]) -> [String] {
        let clean = questions.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        var seen: Set<String> = []
        let unique = clean.filter { seen.insert($0).inserted }
        return unique.isEmpty ? fixed : unique
    }
}

/// What has already been proposed, so as not to propose it again. `stamp` says when: the session for questions,
/// the day for actions. A proposal stays visible within the same `stamp`, never in another one.
public struct SeenMemory {
    private static let limit = 300, used = "used"
    private let defaults: UserDefaults
    private let key: String

    public init(defaults: UserDefaults, key: String) {
        self.defaults = defaults
        self.key = key
    }

    private var marks: [[String]] { defaults.array(forKey: key) as? [[String]] ?? [] }
    private static func name(_ item: String) -> String { item.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) }

    public func isFresh(_ item: String, _ stamp: String) -> Bool {
        let name = Self.name(item)
        return marks.first { $0.first == name }.map { $0.last == stamp } ?? true
    }

    /// Shown: keeps the first time.
    public func show(_ items: [String], _ stamp: String) {
        var list = marks
        for name in items.map(Self.name) where !list.contains(where: { $0.first == name }) { list.append([name, stamp]) }
        defaults.set(Array(list.suffix(Self.limit)), forKey: key)
    }

    /// Tapped: does not come back.
    public func use(_ item: String) {
        let name = Self.name(item)
        defaults.set(Array((marks.filter { $0.first != name } + [[name, Self.used]]).suffix(Self.limit)), forKey: key)
    }
}

/// "Send the photos (13:14)": the text, and the time or date to show on the right.
public func splitWhen(_ line: String) -> (text: String, when: String?) {
    guard let found = line.range(of: #"\s*\([^()]{1,16}\)\.?$"#, options: .regularExpression),
          line[found].contains(where: \.isNumber), found.lowerBound > line.startIndex else { return (line, nil) }
    let when = line[found].trimmingCharacters(in: CharacterSet(charactersIn: " ()."))
    return (String(line[..<found.lowerBound]), when)
}

/// The outcome of reading the list.
public enum TodayFetch: Equatable, Sendable {
    case list(DailyList)
    /// Route missing (404).
    case missing
    /// No usable reply: the last list of the day stays.
    case unreachable
}

/// Feedback on a task: `POST /bracelet/api/today/feedback`.
public struct TaskFeedback: Codable, Equatable, Sendable {
    public enum Action: String, Codable, Sendable { case sent, dismissed }
    public var id: String
    public var action: Action
    public var text: String

    public init(id: String, action: Action, text: String) {
        self.id = id
        self.action = action
        self.text = text
    }
}

/// Feedback not yet confirmed, kept on the iPhone.
public struct TaskFeedbackQueue {
    public static let defaultKey = "whaTaskFeedback"
    private static let limit = 100
    private let defaults: UserDefaults
    private let key: String

    public init(defaults: UserDefaults = .standard, key: String = TaskFeedbackQueue.defaultKey) {
        self.defaults = defaults
        self.key = key
    }

    public var pending: [TaskFeedback] {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([TaskFeedback].self, from: $0) } ?? []
    }

    private func save(_ list: [TaskFeedback]) {
        if list.isEmpty { defaults.removeObject(forKey: key) }
        else { defaults.set(try? JSONEncoder().encode(Array(list.suffix(Self.limit))), forKey: key) }
    }

    public func add(_ feedback: TaskFeedback) { save(pending.filter { $0.id != feedback.id } + [feedback]) }

    public func clear() { defaults.removeObject(forKey: key) }

    /// Oldest first, up to the first one that does not go through.
    /// - Parameter post: sends a body and returns the HTTP code; nil if the server could not be reached.
    public func flush(_ post: (Data) async -> Int?) async {
        while let item = pending.first {
            guard let body = try? JSONEncoder().encode(item), let status = await post(body) else { return }
            // Feedback the server refuses for good must not block the following ones.
            guard (200..<300).contains(status) || [400, 413, 422].contains(status) else { return }
            save(pending.filter { $0 != item })
        }
    }
}

/// The "About you" card.
public enum TaskProfile {
    public static let limit = 600

    /// Counted in code points, as the server does.
    public static func clipped(_ text: String) -> String {
        text.unicodeScalars.count <= limit ? text : String(String.UnicodeScalarView(text.unicodeScalars.prefix(limit)))
    }
}

/// Recognises a pause ended by a second triple tap, from the states announced by the band.
/// The app does not receive the gesture: it is a pause that ended early without the app asking for it.
public struct PauseWatch: Codable, Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
        case nothing
        case resumedByTaps
        /// The pause ended some other way: expiry, app, reboot.
        case ended
    }

    /// Closer than this to the deadline, it is the pause expiring.
    public static let expiryMargin: TimeInterval = 20

    public private(set) var end: Date?
    /// A pause requested or ended by the app: the taps have nothing to do with it.
    public private(set) var byApp = false

    public init() {}

    /// The app has just sent command 10; 0 ends the pause.
    public mutating func appAsked(seconds: UInt32) {
        if seconds > 0 || end != nil { byApp = true }
    }

    public mutating func note(state: BoardState, remaining: TimeInterval, now: Date) -> Outcome {
        switch state {
        case .paused:
            guard remaining > 0 else { return .nothing }
            // The previous one had expired without its end being seen.
            if let end, end <= now { byApp = false }
            end = now.addingTimeInterval(remaining)
            return .nothing
        case .off:
            // While charging the pause keeps running; with nothing left, the band has forgotten it.
            return remaining > 0 || end == nil ? .nothing : finish(.ended)
        case .listening:
            guard let end else { return .nothing }
            return finish(!byApp && end.timeIntervalSince(now) > Self.expiryMargin ? .resumedByTaps : .ended)
        case .still:
            // Resumed long ago and then set down: too late to announce it.
            return end == nil ? .nothing : finish(.ended)
        }
    }

    private mutating func finish(_ outcome: Outcome) -> Outcome {
        end = nil
        byApp = false
        return outcome
    }
}
