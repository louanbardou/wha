import Foundation

// Cross-references for a block of the overview. All the texts come from messages, emails or web
// pages: they are untrusted and must be displayed as they are.

/// How an outside fact relates to what was heard.
public struct ContextLink: Decodable, Hashable, Sendable {
    public enum Kind: String, Sendable {
        case call = "appel"
        case concordant
        /// Merely simultaneous: no link established.
        case sameMoment = "meme_moment"
    }

    public var kind: Kind
    public var source: String
    public var time: Date?
    public var label: String
    public var detail: String

    public init(kind: Kind, source: String, time: Date?, label: String, detail: String = "") {
        self.kind = kind
        self.source = source
        self.time = time
        self.label = label
        self.detail = detail
    }

    private enum Keys: String, CodingKey { case kind, source, time_ms, label, detail }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
            // An unknown type is filed under the weakest one: never claim more than the server does.
        kind = Kind(rawValue: try values.decode(String.self, forKey: .kind)) ?? .sameMoment
        source = (try? values.decode(String.self, forKey: .source)) ?? ""
        time = dateFromMilliseconds(try? values.decode(Double.self, forKey: .time_ms))
        label = try values.decode(String.self, forKey: .label)
        detail = (try? values.decode(String.self, forKey: .detail)) ?? ""
    }

    public var sourceName: String { Self.sourceNames[source] ?? "Other source" }
    public var category: Category { Category.allCases.first { $0.sources.contains(source) } ?? .other }

    private static let sourceNames = [
        "calls": "Phone", "whatsapp_calls": "WhatsApp call", "whatsapp": "WhatsApp", "imessage": "iMessage",
        "mail": "Mail", "calendar": "Calendar", "safari": "Safari", "chrome": "Chrome",
        "mac_usage": "Mac activity", "claude_code": "Claude Code", "git": "Git", "notes": "Notes",
        "obsidian": "Obsidian", "reminders": "Reminders", "spotify": "Spotify", "zoom": "Zoom",
    ]

    /// Grouping of the context, in display order.
    public enum Category: CaseIterable, Sendable {
        case calls, messages, agenda, web, work, music, other

        public var title: String {
            switch self {
            case .calls: return "Calls and meetings"
            case .messages: return "Messages and mail"
            case .agenda: return "Calendar and reminders"
            case .web: return "Web"
            case .work: return "On the Mac and notes"
            case .music: return "Music"
            case .other: return "Other"
            }
        }

        var sources: [String] {
            switch self {
            case .calls: return ["calls", "whatsapp_calls", "zoom"]
            case .messages: return ["whatsapp", "imessage", "mail"]
            case .agenda: return ["calendar", "reminders"]
            case .web: return ["safari", "chrome"]
            case .work: return ["mac_usage", "claude_code", "git", "notes", "obsidian"]
            case .music: return ["spotify"]
            case .other: return []
            }
        }
    }
}

/// One topic of the block, with its time and cross-references.
public struct BlockElement: Decodable, Hashable, Sendable {
    public var text: String
    public var time: Date?
    public var links: [ContextLink]

    public init(text: String, time: Date?, links: [ContextLink] = []) {
        self.text = text
        self.time = time
        self.links = links
    }

    private enum Keys: String, CodingKey { case text, time_ms, links }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        text = try values.decode(String.self, forKey: .text)
        time = dateFromMilliseconds(try? values.decode(Double.self, forKey: .time_ms))
        links = (try? values.decode(LossyArray<ContextLink>.self, forKey: .links))?.elements ?? []
    }
}

/// One of the lines (5 at most) of the open card: one or more topics grouped by the server.
public struct BlockPoint: Decodable, Hashable, Sendable {
    public var text: String
    public var time: Date?
    /// Positions of the grouped topics in the full detail.
    public var elementIndexes: [Int]
    public var links: [ContextLink]

    public init(text: String, time: Date?, elementIndexes: [Int], links: [ContextLink] = []) {
        self.text = text
        self.time = time
        self.elementIndexes = elementIndexes
        self.links = links
    }

    private enum Keys: String, CodingKey { case text, time_ms, element_indexes, links }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        text = try values.decode(String.self, forKey: .text)
        time = dateFromMilliseconds(try? values.decode(Double.self, forKey: .time_ms))
        elementIndexes = (try? values.decode([Int].self, forKey: .element_indexes)) ?? []
        // A point only carries calls and matching content: simultaneity alone (like any unknown
        // type) is never shown there.
        links = ((try? values.decode(LossyArray<ContextLink>.self, forKey: .links))?.elements ?? [])
            .filter { $0.kind != .sameMoment }
    }

    /// The points to show, or none (detailed display) if they do not cover exactly all topics.
    public static func usable(_ points: [BlockPoint]?, subjectCount: Int) -> [BlockPoint] {
        guard let points, !points.isEmpty,
              points.flatMap(\.elementIndexes).sorted() == Array(0..<subjectCount) else { return [] }
        return points
    }
}

private func dateFromMilliseconds(_ value: Double?) -> Date? {
    guard let value, value > 0 else { return nil }
    return Date(timeIntervalSince1970: value / 1000)
}

/// Optional field: an unexpected shape gives `nil` instead of failing the whole day.
public struct Lenient<Value: Decodable>: Decodable {
    public let value: Value?
    public init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
}

/// A list whose unreadable entries are ignored.
public struct LossyArray<Element: Decodable>: Decodable {
    public let elements: [Element]
    public init(from decoder: Decoder) throws {
        var list = try decoder.unkeyedContainer()
        var result: [Element] = []
        while !list.isAtEnd {
            if let element = try list.decode(Lenient<Element>.self).value { result.append(element) }
        }
        elements = result
    }
}
