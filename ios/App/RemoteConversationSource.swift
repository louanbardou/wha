import BraceletCore
import Foundation
import SwiftUI

/// "Ask": the question goes to the server (/bracelet/api/ask), where the agent searches the journal.
/// "Day": the server's journal, hour by hour (day in Paris time).
struct RemoteConversationSource: ConversationDataSource, MuseSender {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static let endpoint = ServerConfig.api.appendingPathComponent("ask")
    private var key: String { JournalAuth.token(.read) }

    /// A request to the journal. With neither account nor key, nothing leaves.
    private func authorized(_ url: URL, timeout: TimeInterval) throws -> URLRequest {
        let key = key
        guard !key.isEmpty else { throw Failure(message: "Sign in to see your day.") }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        return request
    }

    private static func failure(status: Int) -> Failure {
        switch status {
        case 401: return Failure(message: "The server refused the sign-in. Sign in again.")
        case 503: return Failure(message: "The server isn’t ready yet. Try again in a few minutes.")
        default: return Failure(message: "The server couldn’t answer (code \(status)).")
        }
    }

    var canAsk: Bool { !key.isEmpty }
    var hasSummaries: Bool { !key.isEmpty }
    var note: String? { nil }
    var today: Date { Date() }
    var latestExchange: AskExchange? { nil }
    func conversations(on day: Date) async -> [Conversation] { await report(on: day).conversations }

    private static let base = ServerConfig.api.absoluteString + "/"
    /// A single session, with no cache or cookies on disk.
    private static let session = URLSession(configuration: .ephemeral)

    private func get<T: Decodable>(_ path: String, as type: T.Type) async throws -> T {
        let request = try authorized(URL(string: Self.base + path)!, timeout: 30)
        let (data, response) = try await Self.session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw Self.failure(status: status) }
        return try JSONDecoder().decode(T.self, from: data)
    }

    /// State of the syncs (same read key as Day).
    func health() async throws -> HealthReport {
        let request = try authorized(URL(string: Self.base + "health")!, timeout: 20)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await Self.session.data(for: request)
        } catch let error as URLError where error.code == .notConnectedToInternet || error.code == .dataNotAllowed {
            throw HealthFetchError.offline
        } catch {
            throw HealthFetchError.network
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200, let report = try? HealthReport.decode(data) else { throw HealthFetchError.server(status) }
        return report
    }

    func todayList() async -> TodayFetch {
        do {
            let request = try authorized(URL(string: Self.base + "today")!, timeout: 12)
            let (data, response) = try await Self.session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 404 { return .missing }
            guard status == 200 else { return .unreachable }
            return .list(try JSONDecoder().decode(DailyList.self, from: data))
        } catch {
            NSLog("wha today error: %@", String(describing: error))
            return .unreachable
        }
    }

    private func sendJSON(_ path: String, method: String, body: Data) async throws -> Int {
        var request = try authorized(URL(string: Self.base + path)!, timeout: 20)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let (_, response) = try await Self.session.data(for: request)
        return (response as? HTTPURLResponse)?.statusCode ?? 0
    }

    func sendFeedback(_ body: Data) async -> Int? { try? await sendJSON("today/feedback", method: "POST", body: body) }

    private struct ProfileBody: Codable { let profile: String }

    func profile() async throws -> String { try await get("today/profile", as: ProfileBody.self).profile }

    func saveProfile(_ text: String) async throws {
        let status = try await sendJSON("today/profile", method: "PUT", body: JSONEncoder().encode(ProfileBody(profile: text)))
        guard status == 200 else { throw Self.failure(status: status) }
    }

    private struct DayReply: Decodable {
        struct Hour: Decodable {
            let hour: Int; let transcribed_s: Double; let waiting_s: Double
            let received_s: Double?; let elapsed_s: Double?
            let listened_s: Double?; let sent_logged_s: Double?; let kept_logged_s: Double?
        }
        struct Item: Decodable {
            let id: Int; let start_ms: Double; let minutes: Int
            let languages: [String]; let title: String; let summary: String
        }
        struct Block: Decodable {
            let period: String; let title: String; let start_ms: Int; let end_ms: Double
            let subjects: [String]; let tasks: [String]; let conversation_ids: [Int]; let recap: String?
            // Optional and tolerant: an unexpected shape does not fail the day.
            let elements: Lenient<[BlockElement]>?
            let context: Lenient<LossyArray<ContextLink>>?
            let people: Lenient<LossyArray<String>>?
            let points: Lenient<[BlockPoint]>?
        }
        let hours: [Hour]
        let overview: [Block]?
        let conversations: [Item]
        let waiting_s: Double
        let transcribed_until_ms: Double?
    }

    func report(on day: Date) async -> DayReport {
        let date = ParisDay.string(from: day)
        do {
            let reply = try await get("day?date=" + date, as: DayReply.self)
            let conversations = reply.conversations.map {
                Conversation(start: Date(timeIntervalSince1970: $0.start_ms / 1000), title: $0.title, summary: $0.summary,
                             minutes: $0.minutes, languages: $0.languages, detail: nil, remoteID: $0.id)
            }
            return DayReport(
                conversations: conversations,
                // A block made only of noise is not shown.
                overview: (reply.overview ?? []).filter { !$0.subjects.isEmpty }.map { block in
                    OverviewBlock(period: block.period, title: block.title,
                                  start: Date(timeIntervalSince1970: Double(block.start_ms) / 1000),
                                  end: Date(timeIntervalSince1970: block.end_ms / 1000),
                                  recap: block.recap ?? block.subjects.joined(separator: " · "),
                                  subjects: block.subjects, tasks: block.tasks,
                                  conversations: conversations.filter { block.conversation_ids.contains($0.remoteID ?? -1) },
                                  elements: block.elements?.value ?? [],
                                  context: block.context?.value?.elements ?? [],
                                  people: block.people?.value?.elements ?? [],
                                  points: BlockPoint.usable(block.points?.value, subjectCount: block.subjects.count),
                                  startMs: block.start_ms, day: date)
                },
                hours: reply.hours.map {
                    HourActivity(hour: $0.hour, transcribedSeconds: $0.transcribed_s, waitingSeconds: $0.waiting_s,
                                 receivedSeconds: $0.received_s ?? 0, elapsedSeconds: $0.elapsed_s ?? 0,
                                 funnel: Funnel(listened: $0.listened_s ?? 0, sent: $0.sent_logged_s ?? 0, kept: $0.kept_logged_s ?? 0))
                },
                waitingSeconds: reply.waiting_s,
                transcribedUntil: reply.transcribed_until_ms.map { Date(timeIntervalSince1970: $0 / 1000) })
        } catch {
            NSLog("wha day error: %@", String(describing: error))
            return DayReport(conversations: [], failure: error.localizedDescription)
        }
    }

    func delete(_ target: DeletionTarget) async throws -> Int {
        var request = try authorized(URL(string: Self.base + "delete")!, timeout: 30)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try target.body()
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await Self.session.data(for: request)
        } catch {
            NSLog("wha delete error: %@", String(describing: error))
            throw DeletionFailure.network
        }
        return try DeletionTarget.deletedCount(status: (response as? HTTPURLResponse)?.statusCode ?? 0, data: data)
    }

    private struct HistoryReply: Decodable {
        struct Day: Decodable {
            let date: String; let received_s: Double; let speech_s: Double; let elapsed_s: Double
            let listened_s: Double?; let sent_logged_s: Double?; let kept_logged_s: Double?
        }
        let days: [Day]
    }

    func history() async throws -> [DayUsage] {
        let reply = try await get("history?days=180", as: HistoryReply.self)
        // Noon in Paris: the date stays right whatever the phone's time zone.
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "Europe/Paris")
        format.dateFormat = "yyyy-MM-dd HH"
        return reply.days.compactMap { d in
            format.date(from: d.date + " 12").map {
                DayUsage(date: $0, receivedSeconds: d.received_s, speechSeconds: d.speech_s, elapsedSeconds: d.elapsed_s,
                         funnel: Funnel(listened: d.listened_s ?? 0, sent: d.sent_logged_s ?? 0, kept: d.kept_logged_s ?? 0))
            }
        }
    }

    private struct DetailReply: Decodable {
        struct Line: Decodable { let time_ms: Double; let text: String; let uncertain: Bool }
        let summary: String
        let tasks: [String]
        let lines: [Line]
    }

    func detail(id: Int) async throws -> ConversationDetail {
        let reply = try await get("conversation?id=\(id)", as: DetailReply.self)
        // Text from the transcription: shown as is, without Markdown links.
        let summary = reply.summary.replacingOccurrences(of: "[", with: "(").replacingOccurrences(of: "://", with: ":⁄⁄")
        return ConversationDetail(summary: summary, tasks: reply.tasks, excerpts: reply.lines.map {
            Formats.time.string(from: Date(timeIntervalSince1970: $0.time_ms / 1000)) + "  " + $0.text + ($0.uncertain ? "  (uncertain)" : "")
        })
    }

    private struct Reply: Decodable {
        struct Source: Decodable {
            let time_paris: String
            let text: String
            let uncertain_transcription: Bool?
        }
        let answer: String?
        let found: Bool?
        let unsupported: Bool?
        let sources: [Source]?
        let error: String?
        let task_id: String?
    }

    /// Publishes the text as is for the external agent. Only a 202 counts as reception.
    func send(clientID: String, request text: String) async throws {
        var request = try authorized(URL(string: Self.base + "task")!, timeout: 30)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["client_id": clientID, "request": text])
        let response: URLResponse
        do {
            (_, response) = try await Self.session.data(for: request)
        } catch {
            throw MuseSendFailure(status: nil)
        }
        let status = (response as? HTTPURLResponse)?.statusCode
        guard status == 202 else { throw MuseSendFailure(status: status) }
    }

    /// Question about wha itself: the server answers without opening the journal.
    func help(_ question: String, history: [AskThread.Turn]) async throws -> String {
        var request = try authorized(Self.endpoint, timeout: 90)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var object = try JSONSerialization.jsonObject(
            with: AskThread.body(question: question, web: false, id: UUID(), history: history)) as? [String: Any] ?? [:]
        object["help"] = true
        object["ask_only"] = true
        request.httpBody = try JSONSerialization.data(withJSONObject: object)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 90
        let (data, response) = try await URLSession(configuration: configuration).data(for: request)
        struct Answer: Decodable { let answer: String; let help: Bool }
        // "help" in the reply: a server that does not know this mode would search the journal.
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Self.failure(status: 0) }
        return try JSONDecoder().decode(Answer.self, from: data).answer
    }

    func ask(_ question: String, web: Bool) async throws -> AskExchange {
        try await ask(question, web: web, id: UUID(), history: [])
    }

    private func post(_ body: Data) async throws -> (Data, Int) {
        var request = try authorized(Self.endpoint, timeout: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    func cancelAsk(_ id: UUID) async {
        guard let body = try? AskThread.cancelBody(id) else { return }
        _ = try? await post(body)
    }

    func agentDelivery(_ task: String) async -> String? {
        struct Status: Decodable { let state: String; let message: String? }
        guard let body = try? AskThread.statusBody(task), let (data, status) = try? await post(body), status == 200,
              let reply = try? JSONDecoder().decode(Status.self, from: data), reply.state == "sent" else { return nil }
        return reply.message.map(Self.neutral)
    }

    private static func neutral(_ text: String) -> String {
        text.replacingOccurrences(of: "[", with: "(").replacingOccurrences(of: "]", with: ")")
            .replacingOccurrences(of: "<", with: "‹").replacingOccurrences(of: "://", with: ":⁄⁄")
    }

    func ask(_ question: String, web: Bool, id: UUID, history: [AskThread.Turn]) async throws -> AskExchange {
        var request = try authorized(Self.endpoint, timeout: AskWeb.timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try AskThread.body(question: question, web: web, id: id, history: history)
        // Simple version: a question is asked, nothing is ever entrusted to the agent.
        if WhaSimple.enabled, let data = request.httpBody,
           var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
            object["ask_only"] = true
            request.httpBody = try JSONSerialization.data(withJSONObject: object)
        }
        let configuration = URLSessionConfiguration.ephemeral // no cache and no cookies on disk
        configuration.timeoutIntervalForRequest = AskWeb.timeout
        let (data, response) = try await URLSession(configuration: configuration).data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let reply = try? JSONDecoder().decode(Reply.self, from: data)
        guard status == 200, let reply, let answer = reply.answer else {
            switch (status, reply?.error) {
            case (_, "not_signed_in"): throw Failure(message: "The assistant is not signed in to Claude on the server yet.")
            case (429, _): throw Failure(message: "Busy or daily limit reached. Try again later.")
            default: throw Self.failure(status: status)
            }
        }
        // The model's answer is shown as text: the Markdown syntax is neutralised (links included),
        // except bold.
        let safe = Self.neutral(answer)
        let warning = (reply.unsupported ?? false) ? "\n\nNo source supports this answer: don’t rely on it." : ""
        let quotes = (reply.sources ?? []).map {
            Quote(timeParis: $0.time_paris, text: $0.text, uncertain: $0.uncertain_transcription == true)
        }
        return AskExchange(question: question, answer: safe + warning, sources: quotes, agentTask: reply.task_id)
    }
}
