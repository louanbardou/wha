import Foundation

/// The "M" checkbox of Ask: a plain send to the server, with no follow-up. The only thing remembered is the
/// identifier of the last unconfirmed send, so that resending the same text does not create a duplicate if
/// the server had in fact received it.
public struct MusePendingSend {
    public static let maximumLength = 2000

    private struct Pending: Codable {
        let clientID: String
        let request: String
    }

    public static let defaultKey = "musePendingSend"
    private let defaults: UserDefaults
    private let key: String

    public init(defaults: UserDefaults = .standard, key: String = MusePendingSend.defaultKey) {
        self.defaults = defaults
        self.key = key
    }

    /// The text as it will leave: only leading and trailing whitespace is removed.
    public static func request(from draft: String) -> String {
        draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Counted in code points, as a server does; never more lenient than counting characters.
    public static func isSendable(_ request: String) -> Bool {
        (1...maximumLength).contains(request.unicodeScalars.count)
    }

    /// To call before the POST: the same identifier as long as the text has not changed, otherwise a new one.
    public func clientID(for request: String) -> String {
        // Byte-by-byte comparison: `==` on String treats differently encoded texts as equal.
        if let pending, pending.request.utf8.elementsEqual(request.utf8) { return pending.clientID }
        let new = Pending(clientID: UUID().uuidString.lowercased(), request: request)
        defaults.set(try? JSONEncoder().encode(new), forKey: key)
        return new.clientID
    }

    /// The server confirmed reception (202): the next send, even identical, is a new request.
    public func confirm(_ clientID: String) {
        if pending?.clientID == clientID { defaults.removeObject(forKey: key) }
    }

    private var pending: Pending? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Pending.self, from: $0) }
    }
}
