import Foundation

/// Where the self-hosted services live. Set at build time (Config.xcconfig → Info.plist);
/// without it (unit tests), the example.com placeholders apply.
public enum ServerConfig {
    /// Journal server: `/bracelet/api`, `/wha/...`.
    public static let host = setting("WhaServerHost") ?? "example.com"
    /// Account service and public pages: `/sync`, `/terms.html`, `/privacy.html`, `/download.html`.
    public static let accountHost = setting("WhaAccountHost") ?? "wha.\(host)"
    public static let supportEmail = setting("WhaSupportEmail") ?? "support@\(host)"

    public static let api = URL(string: "https://\(host)/bracelet/api")!

    private static func setting(_ key: String) -> String? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String,
              !value.isEmpty, !value.hasPrefix("$(") else { return nil }
        return value
    }
}
