import Foundation

// "Recordings" screen: what is never shown (failed transcription), and grouping into cards
// (at most 8 per day). Pure functions: nothing is deleted, only hidden.

/// Titles and summaries the model invents when transcription produced nothing.
public enum TranscriptionFailure {
    private static let phrases = [
        // titles
        "unclear input", "unclear conversation", "unclear audio", "brief utterance", "brief exchange",
        "brief interruption", "insufficient transcript", "insufficient content", "insufficient input",
        "short exclamation", "conversation snippet", "no usable content", "no usable transcript",
        "no meaningful content", "minimal content", "unintelligible",
        // summaries
        "the provided content is too", "provided content is too", "transcript contains only",
        "content is empty", "empty transcript", "empty content", "unclear or empty", "too short to",
        "too brief to", "not enough content", "nothing to summarize", "nothing to summarise",
        "unable to summarize", "unable to summarise", "cannot be summarized", "cannot be summarised",
    ]

    private static func normalized(_ text: String) -> String {
        text.replacingOccurrences(of: "’", with: "'").lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A title, a summary or an isolated topic.
    public static func isFailedText(_ text: String) -> Bool {
        let value = normalized(text)
        return !value.isEmpty && phrases.contains { value.contains($0) }
    }

    /// A conversation: failed title or summary, or neither.
    public static func isFailed(title: String, summary: String) -> Bool {
        if normalized(title).isEmpty && normalized(summary).isEmpty { return true }
        return isFailedText(title) || isFailedText(summary)
    }
}

/// What has to be known about a conversation to file it. `id` is chosen by the caller (for instance its rank).
public struct RecordingEntry: Equatable, Sendable {
    public var id: Int
    public var start: Date
    public var end: Date
    public var title: String

    public init(id: Int, start: Date, end: Date, title: String) {
        self.id = id; self.start = start; self.end = end; self.title = title
    }
}

/// A card: conversations close in time.
public struct RecordingGroup: Equatable, Sendable {
    /// The conversations' `id`s, oldest to newest.
    public var members: [Int]
    public var start: Date
    public var end: Date
    /// The themes in order, without duplicates.
    public var themes: [String]

    public var title: String { RecordingGroups.title(themes: themes) }
}

public enum RecordingGroups {
    public static let maxCards = 8
    public static let gap: TimeInterval = 30 * 60

    /// Merges conversations at most `gap` seconds apart, then joins the smallest neighbours until
    /// there are at most `maxCards` cards. Chronological order; no conversation is lost.
    public static func make(_ entries: [RecordingEntry], maxCards: Int = RecordingGroups.maxCards,
                            gap: TimeInterval = RecordingGroups.gap) -> [RecordingGroup] {
        let sorted = entries.enumerated().sorted {
            $0.element.start == $1.element.start ? $0.offset < $1.offset : $0.element.start < $1.element.start
        }.map(\.element)
        var groups: [RecordingGroup] = []
        for entry in sorted {
            let theme = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if let last = groups.last, entry.start.timeIntervalSince(last.end) <= gap {
                groups[groups.count - 1] = merged(last, RecordingGroup(members: [entry.id], start: entry.start,
                                                                       end: max(entry.end, entry.start), themes: theme.isEmpty ? [] : [theme]))
            } else {
                groups.append(RecordingGroup(members: [entry.id], start: entry.start, end: max(entry.end, entry.start),
                                             themes: theme.isEmpty ? [] : [theme]))
            }
        }
        let limit = max(1, maxCards)
        while groups.count > limit {
            // The smallest pair of neighbours; on a tie, the closest in time, then the oldest.
            var best = 0
            var bestScore = (Int.max, TimeInterval.greatestFiniteMagnitude)
            for i in 0..<(groups.count - 1) {
                let score = (groups[i].members.count + groups[i + 1].members.count,
                             groups[i + 1].start.timeIntervalSince(groups[i].end))
                if score.0 < bestScore.0 || (score.0 == bestScore.0 && score.1 < bestScore.1) { best = i; bestScore = score }
            }
            groups[best] = merged(groups[best], groups[best + 1])
            groups.remove(at: best + 1)
        }
        return groups
    }

    private static func merged(_ a: RecordingGroup, _ b: RecordingGroup) -> RecordingGroup {
        RecordingGroup(members: a.members + b.members, start: min(a.start, b.start), end: max(a.end, b.end),
                       themes: unique(a.themes + b.themes))
    }

    /// Without blanks or duplicates (case ignored), in order.
    public static func unique(_ themes: [String]) -> [String] {
        var seen = Set<String>()
        return themes.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    /// "Coffee · Alex · company launch", then "+N" for the extra themes.
    public static func title(themes: [String], visible: Int = 3) -> String {
        let all = unique(themes.filter { !TranscriptionFailure.isFailedText($0) })
        guard !all.isEmpty else { return "" }
        let shown = all.prefix(visible).joined(separator: " · ")
        return all.count > visible ? "\(shown) +\(all.count - visible)" : shown
    }
}

extension DeletionTarget {
    /// Deleting a day: the identifiers, without duplicates, in batches (500 by default).
    public static func batches(ids: [Int], size: Int = 500) -> [DeletionTarget] {
        let all = Array(Set(ids)).sorted()
        guard !all.isEmpty, size > 0 else { return [] }
        return stride(from: 0, to: all.count, by: size).map { .conversations(Array(all[$0..<min($0 + size, all.count)])) }
    }
}
