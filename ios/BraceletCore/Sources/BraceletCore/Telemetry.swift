import Foundation

/// A reading of the band's state, for monitoring (/admin): numbers and fixed words, no sound and no text.
/// The names sent are those kept by `server/sync/telemetry.py`.
public struct TelemetryRecord: Codable, Equatable {
    public var id = UUID().uuidString.lowercased()
    /// Unix seconds.
    public var at = 0
    /// "tick", "change" or "launch".
    public var why = "tick"
    /// "ready", "away" or "bluetooth_off".
    public var link = "away"
    /// Known only with the band connected.
    public var state: String?
    public var usb: Bool?
    public var charging: Bool?
    public var full: Bool?
    public var flashError: Bool?
    public var battery: Int?
    public var backlogSeconds: Double?
    public var speed: Double?
    public var session: UInt32?
    /// When the band returns or at relaunch: cause of the interruption and its duration.
    public var cut: String?
    public var awaySeconds: Int?
    public var marginDecibels: Int?
    public var minimumTenths: Int?
    /// "ok", "unreachable", "refused_key", "disk_full" or "refused".
    public var upload: String?
    /// Counters in frames since the start of the app session.
    public var saved: Int?
    public var silent: Int?
    public var micOff: Int?
    public var missing: Int?
    public var dropped: Int?

    public init() {}

    enum CodingKeys: String, CodingKey {
        case id, at, why, link, state, usb, charging, full, battery, speed, session, cut, upload, saved, silent, missing, dropped
        case flashError = "flash_error", backlogSeconds = "backlog_s", awaySeconds = "away_s"
        case marginDecibels = "margin_db", minimumTenths = "min_tenths", micOff = "mic_off"
    }

    public static let tickInterval = 300

    /// Is this reading worth keeping after `last`? Returns its reason, or nil.
    public func reason(after last: TelemetryRecord?) -> String? {
        guard let last else { return "change" }
        // A backlog on the band appearing or disappearing is a change.
        let late = (backlogSeconds ?? 0) >= 30, wasLate = (last.backlogSeconds ?? 0) >= 30
        if link != last.link || state != last.state || usb != last.usb || charging != last.charging || full != last.full
            || flashError != last.flashError || upload != last.upload || marginDecibels != last.marginDecibels
            || minimumTenths != last.minimumTenths || cut != nil || late != wasLate { return "change" }
        // While catching up, one point per minute to measure the speed.
        return at - last.at >= (late ? 60 : Self.tickInterval) ? "tick" : nil
    }
}

/// Readings waiting to be sent, one per line, kept on disk.
public struct TelemetryQueue {
    public static let capacity = 20_000
    public static let batch = 200
    public let url: URL
    public private(set) var records: [TelemetryRecord]
    private let protection: FileProtectionType?

    public init(url: URL, protection: FileProtectionType? = nil) {
        self.url = url
        self.protection = protection
        let lines = (try? Data(contentsOf: url))?.split(separator: UInt8(ascii: "\n")) ?? []
        records = lines.compactMap { try? JSONDecoder().decode(TelemetryRecord.self, from: Data($0)) }
    }

    public mutating func append(_ record: TelemetryRecord) {
        records.append(record)
        if records.count > Self.capacity { records.removeFirst(records.count - Self.capacity + Self.capacity / 10) }
        save()
    }

    public var next: [TelemetryRecord] { Array(records.prefix(Self.batch)) }

    public mutating func remove(_ sent: [TelemetryRecord]) {
        let ids = Set(sent.map(\.id))
        records.removeAll { ids.contains($0.id) }
        save()
    }

    public mutating func clear() {
        records = []
        save()
    }

    private func save() {
        let encoder = JSONEncoder()
        var data = Data()
        for r in records {
            if let line = try? encoder.encode(r) { data.append(line); data.append(UInt8(ascii: "\n")) }
        }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var attributes: Data.WritingOptions = [.atomic]
        #if os(iOS)
        if protection != nil { attributes.insert(.completeFileProtectionUntilFirstUserAuthentication) }
        #endif
        try? data.write(to: url, options: attributes)
    }
}

extension AccountClient {
    /// `POST /api/telemetry`. Returns without error only if the service processed the batch.
    public func sendTelemetry(_ records: [TelemetryRecord], token: String, device: String, app: String,
                              session: URLSession = URLSession.shared) async throws {
        struct Body: Encodable { let device: String; let app: String; let records: [TelemetryRecord] }
        var r = URLRequest(url: base.appendingPathComponent("api/telemetry"), timeoutInterval: 30)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        r.httpBody = try JSONEncoder().encode(Body(device: device, app: app, records: records))
        let response: URLResponse
        do { (_, response) = try await session.data(for: r) } catch { throw AccountError.offline }
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200: return
        case 401: throw AccountError.wrongCredentials
        case 429: throw AccountError.tooMany
        case let code: throw AccountError.server(code)
        }
    }
}
