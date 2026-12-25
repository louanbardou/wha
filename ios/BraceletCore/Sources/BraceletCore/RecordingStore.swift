import Foundation

public enum RetentionPolicy {
    /// `days == 0` means unlimited retention.
    public static func isExpired(modified: Date, now: Date, days: Int) -> Bool {
        days > 0 && now.timeIntervalSince(modified) > Double(days) * 86400
    }
}

/// Segment folder: excluded from backup, with data protection.
public struct RecordingStore {
    public let directory: URL
    /// Files stay readable with the screen locked (after the first unlock): required to upload them
    /// to the server while the iPhone is in a pocket.
    public static let protection = FileProtectionType.completeUntilFirstUserAuthentication

    public init(directory: URL) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: Self.protection])
        try FileManager.default.setAttributes([.protectionKey: Self.protection], ofItemAtPath: directory.path)
        try Self.excludeFromBackup(directory)
    }

    public static func excludeFromBackup(_ url: URL) throws {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    /// Newest to oldest (the name contains the start timestamp).
    public func segmentURLs() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == SegmentWriter.fileExtension }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    public func delete(_ url: URL) throws {
        try FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: UploadMarker.url(for: url))
        try? FileManager.default.removeItem(at: MusicMarker.url(for: url))
    }

    /// The modification date (last write) is authoritative. A file NOT confirmed by the server is never purged.
    @discardableResult
    public func purge(retentionDays: Int, now: Date = Date(), keeping active: URL? = nil) throws -> Int {
        var removed = 0
        for url in try segmentURLs() where url.lastPathComponent != active?.lastPathComponent && UploadMarker.isSent(url) {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let modified = attributes[.modificationDate] as? Date,
                  RetentionPolicy.isExpired(modified: modified, now: now, days: retentionDays) else { continue }
            try delete(url)
            removed += 1
        }
        return removed
    }
}
