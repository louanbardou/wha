import Foundation

/// The single choice of what unlocks the journal API: the wha. account token or the built-in key.
public enum JournalCredential {
    /// - Parameters:
    ///   - account: account token, nil if nobody is signed in.
    ///   - developer: true only if the server said so for this account.
    ///   - compiled: key baked into this build of the app; empty in a distributed build.
    ///   - demo: demonstration or sample data: nothing must leave.
    /// - Returns: the value to put after "Bearer", or an empty string: send nothing.
    public static func choose(account: String?, developer: Bool, compiled: String, demo: Bool = false) -> String {
        guard !demo else { return "" }
        let token = account ?? ""
        if !token.isEmpty && !developer { return token }
        // A missing build variable must not pass for a key.
        if !compiled.isEmpty && !compiled.hasPrefix("$(") { return compiled }
        return token
    }
}
