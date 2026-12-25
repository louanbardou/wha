import BraceletCore
import Foundation

/// What unlocks the journal API, read again at each request: the sign-in can change at any time.
enum JournalAuth {
    enum Key: String {
        case upload = "BraceletUploadToken", read = "BraceletReadToken"
    }

    private static let ownersKey = "whaCaptureOwners"

    /// The signed-in account's email, or empty.
    static var account: String { UserDefaults.standard.string(forKey: "whaEmail") ?? "" }

    /// Empty string: send nothing.
    static func token(_ key: Key) -> String {
        let defaults = UserDefaults.standard
        // The keychain survives a reinstall: with no saved email, nobody is signed in.
        return JournalCredential.choose(account: account.isEmpty ? nil : WhaKeychain.read(),
                                        developer: defaults.bool(forKey: "whaDeveloper"),
                                        compiled: Bundle.main.object(forInfoDictionaryKey: key.rawValue) as? String ?? "",
                                        demo: WhaSample.screen != nil)
    }

    // MARK: - Who owns what was captured

    static func owners() -> CaptureOwners {
        let defaults = UserDefaults.standard
        var value = defaults.data(forKey: ownersKey).flatMap { try? JSONDecoder().decode(CaptureOwners.self, from: $0) }
            ?? CaptureOwners()
        // Signed in before these periods existed: what is waiting belongs to this account.
        if value.periods.isEmpty && !account.isEmpty {
            value.signedIn(account, at: 0)
            value.setDeveloper(defaults.bool(forKey: "whaDeveloper"), account: account)
            save(value)
        }
        return value
    }

    /// To call before saving the new email. - Returns: true if the phone changes account.
    static func claim(_ email: String) -> Bool {
        var value = owners()
        let changed = value.signedIn(email, at: Int(Date().timeIntervalSince1970 * 1000))
        save(value)
        return changed
    }

    static func noteDeveloper(_ developer: Bool, account: String) {
        var value = owners()
        value.setDeveloper(developer, account: account)
        save(value)
    }

    private static func save(_ value: CaptureOwners) {
        UserDefaults.standard.set(try? JSONEncoder().encode(value), forKey: ownersKey)
    }
}
