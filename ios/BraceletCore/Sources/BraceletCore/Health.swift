import Foundation

/// State of the syncs, as given by `GET /bracelet/api/health`.
public struct HealthReport: Codable, Equatable, Sendable {
    public struct Problem: Codable, Equatable, Sendable, Identifiable {
        public let code: String
        public let message: String
        public let since: Date?
        public var id: String { code }

        public init(code: String, message: String, since: Date? = nil) {
            self.code = code
            self.message = message
            self.since = since
        }
    }

    public var checkedAt: Date?
    public var problems: [Problem]
    public var lastExport: Date?
    public var lastSegment: Date?
    public var lastTranscription: Date?
    public var lastOverview: Date?
    /// Per export source: last data received by the Mac. For information only.
    public var sources: [String: Date]

    public init(checkedAt: Date?, problems: [Problem], lastExport: Date? = nil, lastSegment: Date? = nil,
                lastTranscription: Date? = nil, lastOverview: Date? = nil, sources: [String: Date] = [:]) {
        self.checkedAt = checkedAt
        self.problems = problems
        self.lastExport = lastExport
        self.lastSegment = lastSegment
        self.lastTranscription = lastTranscription
        self.lastOverview = lastOverview
        self.sources = sources
    }

    private struct Wire: Decodable {
        struct Item: Decodable { let code: String; let message: String; let since: String? }
        struct Info: Decodable {
            struct Export: Decodable { let last_success_at: String?; let sources: [String: String]? }
            struct Voice: Decodable { let last_segment_at: String?; let last_transcribed_at: String? }
            struct Overview: Decodable { let last_trigger_at: String? }
            let export: Export?
            let voice: Voice?
            let overview: Overview?
        }
        let state: String
        let checked_at: String?
        let problems: [Item]
        // Details are optional: an unexpected shape never hides a problem.
        let info: Lenient<Info>?
    }

    /// Server reply. Throws if it is not a health report.
    public static func decode(_ data: Data) throws -> HealthReport {
        let wire = try JSONDecoder().decode(Wire.self, from: data)
        let format = ISO8601DateFormatter()
        let date: (String?) -> Date? = { $0.flatMap { format.date(from: $0) } }
        var problems = wire.problems.map { Problem(code: $0.code, message: $0.message, since: date($0.since)) }
        if wire.state != "ok" && problems.isEmpty {
            problems = [Problem(code: "unknown", message: "The server reports a problem")]
        }
        let info = wire.info?.value
        return HealthReport(checkedAt: date(wire.checked_at), problems: problems,
                            lastExport: date(info?.export?.last_success_at),
                            lastSegment: date(info?.voice?.last_segment_at),
                            lastTranscription: date(info?.voice?.last_transcribed_at),
                            lastOverview: date(info?.overview?.last_trigger_at),
                            sources: (info?.export?.sources ?? [:]).compactMapValues { date($0) })
    }
}

public enum HealthFetchError: Error, Equatable, Sendable {
    /// The server answered, but not with a health report (HTTP code).
    case server(Int)
    /// The server could not be reached.
    case network
    /// The phone has no network: that says nothing about the server.
    case offline
}

/// What the app knows about health, kept from one launch to the next.
public struct HealthState: Codable, Equatable, Sendable {
    public static let staleAfter: TimeInterval = 20 * 60
    /// A single failure says nothing: several are needed, spread over time.
    public static let failuresNeeded = 3
    public static let failingFor: TimeInterval = 10 * 60
    /// Beyond this gap between two failures (app closed), the count starts again.
    public static let failureGap: TimeInterval = 60 * 60

    public private(set) var report: HealthReport?
    public private(set) var failures = 0
    public private(set) var failingSince: Date?
    private var lastFailureAt: Date?
    private var lastFailure: Int?

    public init() {}

    public mutating func succeeded(_ report: HealthReport) {
        self.report = report
        failures = 0
        failingSince = nil
        lastFailureAt = nil
        lastFailure = nil
    }

    public mutating func failed(_ error: HealthFetchError, at now: Date) {
        if error == .offline { return }
        if let last = lastFailureAt, now.timeIntervalSince(last) > Self.failureGap {
            failures = 0
            failingSince = nil
        }
        failures += 1
        failingSince = failingSince ?? now
        lastFailureAt = now
        if case .server(let code) = error { lastFailure = code } else { lastFailure = nil }
    }

    /// The problems to show. Empty: nothing on screen.
    public func problems(at now: Date) -> [HealthReport.Problem] {
        var list = report?.problems ?? []
        if let since = failingSince, let last = lastFailureAt, failures >= Self.failuresNeeded,
           last.timeIntervalSince(since) >= Self.failingFor {
            let message = lastFailure.map { "The server does not give its state (code \($0))" }
                ?? "The server is unreachable"
            list.append(.init(code: "server_unreachable", message: message, since: since))
        }
        return list
    }

    /// A report that is already stale on arrival means "the check is no longer running".
    public static func checkedStale(_ report: HealthReport, at now: Date) -> HealthReport {
        if report.problems.contains(where: { $0.code == "health_stale" }) { return report }
        if let checked = report.checkedAt, now.timeIntervalSince(checked) <= staleAfter { return report }
        var stale = report
        stale.problems = [.init(code: "health_stale", message: "The check is no longer running",
                                since: report.checkedAt?.addingTimeInterval(staleAfter))]
        return stale
    }
}

/// At most one notification per problem per day.
public struct HealthNotificationLog: Codable, Equatable, Sendable {
    private var days: [String: String] = [:]

    public init() {}

    public func unannounced(_ problems: [HealthReport.Problem], day: String) -> [HealthReport.Problem] {
        problems.filter { days[$0.code] != day }
    }

    public mutating func announced(_ problems: [HealthReport.Problem], day: String) {
        days = days.filter { $0.value == day }
        for problem in problems { days[problem.code] = day }
    }
}
