import Foundation

/// Dictation appends to what is already written. Apple restarts its sentence from scratch after a silence:
/// the previous sentence is then kept.
public struct DictationText {
    private var kept: [String]
    private var current = ""

    public init(already typed: String = "") {
        let clean = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        kept = clean.isEmpty ? [] : [clean]
    }

    public var text: String { (kept + [current]).filter { !$0.isEmpty }.joined(separator: " ") }

    /// A partial result. `closesUtterance`: Apple signals the end of the sentence with this result.
    public mutating func hear(_ partial: String, closesUtterance: Bool = false) {
        let next = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.restarted(from: current, to: next) { commit() }
        if !next.isEmpty { current = next }
        if closesUtterance { commit() }
    }

    public mutating func commit() {
        if !current.isEmpty { kept.append(current) }
        current = ""
    }

    /// A correction keeps the beginning or the length; a fresh start loses both.
    static func restarted(from old: String, to new: String) -> Bool {
        guard old.count >= 12, !new.isEmpty, new.count * 2 < old.count else { return false }
        let first = { (s: String) in s.lowercased().split(separator: " ").first.map(String.init) ?? "" }
        return first(old) != first(new)
    }
}

/// Bodies of the chat thread's calls to POST /bracelet/api/ask.
public enum AskThread {
    public struct Turn: Equatable {
        public let question: String
        public let answer: String
        public init(question: String, answer: String) { self.question = question; self.answer = answer }
    }

    /// The server refuses a body larger than 8 KB.
    public static let maximumBody = 7_800

    public static func body(question: String, web: Bool, id: UUID, history: [Turn]) throws -> Data {
        var turns = history.suffix(4).map { ["q": String($0.question.prefix(600)), "a": String($0.answer.prefix(900))] }
        while true {
            var object: [String: Any] = ["question": question, "id": id.uuidString]
            if web { object["web"] = true }
            if !turns.isEmpty { object["history"] = turns }
            let data = try JSONSerialization.data(withJSONObject: object)
            if data.count <= maximumBody || turns.isEmpty { return data }
            turns.removeFirst()
        }
    }

    public static func cancelBody(_ id: UUID) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["cancel": id.uuidString])
    }

    public static func statusBody(_ task: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["task": task])
    }
}
