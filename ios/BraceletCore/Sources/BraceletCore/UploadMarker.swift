import Foundation

/// A segment is only marked "sent" after the server confirms it (identical SHA-256).
public enum UploadMarker {
    public static func url(for segment: URL) -> URL { segment.appendingPathExtension("sent") }
    public static func isSent(_ segment: URL) -> Bool {
        FileManager.default.fileExists(atPath: url(for: segment).path)
    }
    public static func markSent(_ segment: URL, protection: FileProtectionType? = nil) {
        guard FileManager.default.fileExists(atPath: segment.path) else { return }
        var attributes: [FileAttributeKey: Any] = [:]
        if let protection { attributes[.protectionKey] = protection }
        FileManager.default.createFile(atPath: url(for: segment).path, contents: Data(), attributes: attributes)
    }
}
