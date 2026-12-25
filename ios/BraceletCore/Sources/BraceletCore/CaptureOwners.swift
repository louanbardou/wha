import Foundation

/// Who owns what the band captured, based on the capture time: the last account signed in at that
/// moment. Signing out changes nothing; only another account signing in opens a new period. Whatever
/// does not belong to the current account stays on the iPhone, without being erased.
public struct CaptureOwners: Codable, Equatable {
    public struct Period: Codable, Equatable {
        public var fromMs: Int
        /// Fingerprint of the email address.
        public var owner: String
    }

    public private(set) var periods: [Period] = []
    /// Accounts the server reported as developers: their journal is that of the built-in key.
    public private(set) var developers: Set<String> = []
    public init() {}

    private static func id(_ account: String) -> String { VoiceFolder.name(owner: account) }

    /// - Returns: true if another account held the phone until now.
    @discardableResult
    public mutating func signedIn(_ account: String, at ms: Int) -> Bool {
        guard !account.isEmpty else { return false }
        let id = Self.id(account)
        guard let last = periods.last else {
            // The first known account takes over what came before: nobody else can claim it.
            periods = [Period(fromMs: 0, owner: id)]
            return false
        }
        guard last.owner != id else { return false }
        periods.append(Period(fromMs: max(ms, last.fromMs + 1), owner: id))
        return true
    }

    public mutating func setDeveloper(_ value: Bool, account: String) {
        guard !account.isEmpty else { return }
        if value { developers.insert(Self.id(account)) } else { developers.remove(Self.id(account)) }
    }

    /// - Parameters:
    ///   - from: start of the capture, in Unix milliseconds; nil if it cannot be dated.
    ///   - account: the signed-in account; empty: upload with the built-in key only.
    public func allows(from: Int?, to: Int?, account: String) -> Bool {
        guard let first = periods.first else { return true }
        var found: Set<String> = [first.owner]
        if periods.count > 1 {
            guard let from, let to else { return false }
            found = [periods.last { $0.fromMs <= from }?.owner ?? first.owner]
            found.formUnion(periods.filter { $0.fromMs > from && $0.fromMs <= to }.map(\.owner))
        }
        // Straddles two accounts: belongs to nobody.
        guard found.count == 1, let owner = found.first else { return false }
        return account.isEmpty ? developers.contains(owner) : owner == Self.id(account)
    }
}
