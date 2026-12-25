import Foundation

// Deleting an item of "Day": the request sent to the server, its reply, what disappears from the
// screen, the protection against automatic refresh and the swipe rules.

/// A day's date as the server expects it: yyyy-MM-dd, Paris time.
public enum ParisDay {
    public static func string(from date: Date) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.calendar = Calendar(identifier: .gregorian)
        format.timeZone = TimeZone(identifier: "Europe/Paris")
        format.dateFormat = "yyyy-MM-dd"
        return format.string(from: date)
    }
}

/// What the server is asked to stop taking into account.
public enum DeletionTarget: Hashable, Sendable {
    case conversations([Int])
    /// `startMs`: the block's `start_ms`, exactly as received from the server.
    case block(date: String, startMs: Int)

    /// JSON body of `POST /bracelet/api/delete`.
    public func body() throws -> Data {
        let object: [String: Any]
        switch self {
        case .conversations(let ids): object = ["conversation_ids": ids]
        case .block(let date, let startMs): object = ["date": date, "block_start_ms": startMs]
        }
        return try JSONSerialization.data(withJSONObject: object, options: .sortedKeys)
    }

    /// Identity of a card, the same from one refresh to the next.
    public var key: String {
        switch self {
        case .conversations(let ids): return "c" + ids.map(String.init).joined(separator: ",")
        case .block(_, let startMs): return "b\(startMs)"
        }
    }

    /// Number of items deleted as announced by the server. Only a 200 with `{"deleted": n}` counts as deletion.
    public static func deletedCount(status: Int, data: Data) throws -> Int {
        struct Reply: Decodable { let deleted: Int }
        guard status == 200 else { throw DeletionFailure.status(status) }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else { throw DeletionFailure.badReply }
        return reply.deleted
    }
}

public enum DeletionFailure: LocalizedError, Equatable {
    /// No reply: whether the server deleted anything is unknown.
    case network
    case status(Int)
    case badReply

    public var errorDescription: String? {
        switch self {
        case .network: return "Deletion not confirmed (network)."
        case .status(401), .status(403): return "Failed: the server refuses the key."
        case .status(429): return "Failed: server busy, try again later."
        case .status(let code): return "Failed: server replied with code \(code)."
        case .badReply: return "Failed: unreadable server reply."
        }
    }
}

/// What must disappear from the screen once the deletion is confirmed.
public struct Removal: Equatable, Sendable {
    public private(set) var conversationIDs: Set<Int> = []
    public private(set) var blockStarts: Set<Int> = []

    public init() {}

    /// `blocks`: the blocks on screen. Deleting a block also removes its conversations.
    public init(_ target: DeletionTarget, blocks: [(startMs: Int, conversationIDs: [Int])]) {
        switch target {
        case .conversations(let ids):
            conversationIDs = Set(ids)
        case .block(_, let startMs):
            blockStarts = [startMs]
            conversationIDs = Set(blocks.filter { $0.startMs == startMs }.flatMap(\.conversationIDs))
        }
    }

    public mutating func formUnion(_ other: Removal) {
        conversationIDs.formUnion(other.conversationIDs)
        blockStarts.formUnion(other.blockStarts)
    }

    public func hides(conversationID: Int?) -> Bool { conversationID.map(conversationIDs.contains) ?? false }
    public func hides(blockStartMs: Int?) -> Bool { blockStartMs.map(blockStarts.contains) ?? false }
}

/// Deletions in progress, and the "Day" replies made doubtful because of them: a day requested
/// before or during a deletion could bring the card back, or remove it before the server
/// has confirmed.
public struct DeletionTracker: Equatable, Sendable {
    public private(set) var pending: Set<String> = []
    private var revision = 0

    public init() {}

    public func isPending(_ key: String) -> Bool { pending.contains(key) }

    /// `false` if this card is already being deleted.
    public mutating func begin(_ key: String) -> Bool {
        guard pending.insert(key).inserted else { return false }
        revision += 1
        return true
    }

    /// Success or failure.
    public mutating func finish(_ key: String) {
        if pending.remove(key) != nil { revision += 1 }
    }

    /// To take before requesting the day.
    public func ticket() -> Int { revision }

    /// May the reply requested with this ticket replace the displayed day?
    public func accepts(_ ticket: Int) -> Bool { pending.isEmpty && ticket == revision }
}

/// Swiping a card to the left deletes it: no button and no confirmation.
public enum SwipeReveal {
    /// Distance to reach on release in order to delete.
    public static let deleteDistance: Double = 110
    /// A quick flick is enough from this distance on.
    public static let flickDistance: Double = 60
    public static let flickVelocity: Double = 900

    /// The gesture is only taken if it is clearly horizontal and to the left. Otherwise it stays with scrolling
    /// and with the back swipe from the edge.
    public static func shouldBegin(velocityX: Double, velocityY: Double) -> Bool {
        velocityX < 0 && -velocityX > abs(velocityY) * 1.5
    }

    /// The card follows the finger to the left only.
    public static func offset(translation: Double) -> Double { min(translation, 0) }

    /// On release. Coming back to the right before letting go cancels.
    public static func deletes(offset: Double, velocityX: Double) -> Bool {
        if velocityX > 300 { return false }
        return offset <= -deleteDistance || (offset <= -flickDistance && velocityX <= -flickVelocity)
    }
}
