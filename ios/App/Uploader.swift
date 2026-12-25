import BraceletCore
import CryptoKit
import Foundation
import UIKit

/// Uploads each finished segment to the server, in a background session. A segment is only marked "sent"
/// if the server returns the same SHA-256. On failure, the file stays and will be sent again.
@MainActor
final class Uploader: NSObject, ObservableObject {
    static let sessionIdentifier = "bracelet.upload"
    private static let realBase = ServerConfig.api.appendingPathComponent("segments")
    private static var base: URL { debugRedirect(realBase) }

    #if DEBUG
    /// End-to-end tests: uploads go to a closed local port (a real connection error), as when offline.
    static var simOffline = false
    #endif

    static func debugRedirect(_ url: URL) -> URL {
        #if DEBUG
        if simOffline {
            var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
            parts.scheme = "http"; parts.host = "127.0.0.1"; parts.port = 9
            return parts.url!
        }
        #endif
        return url
    }

    @Published private(set) var pending = 0
    @Published private(set) var lastSuccess: Date?
    @Published private(set) var lastError: String?
    /// The same in one word, for monitoring.
    private(set) var failure = "ok"
    @Published private(set) var revision = 0

    /// Provides the finished files (never the one being written).
    var closedSegments: () -> [URL] = { [] }
    var backgroundCompletion: (() -> Void)?
    /// Markers (double tap) waiting for the server's confirmation.
    var markers: MarkerStore?
    private var markerTask: Task<Void, Never>?
    private var markersAgain = false
    /// Examines each segment before its first upload.
    var musicFilter: MusicFilter?

    /// Account or built-in key, read again at each upload.
    private var token: String { JournalAuth.token(.upload) }
    private var session: URLSession!
    private var responses: [Int: Data] = [:]
    private var sweeping = false
    /// Start and end of capture of the files already read.
    private var spans: [String: (from: Int, to: Int)] = [:]
    private var accountObserver: NSObjectProtocol?

    override init() {
        super.init()
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        configuration.urlCache = nil
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: .main)
        accountObserver = NotificationCenter.default.addObserver(forName: WhaStore.accountLeft, object: nil,
                                                                 queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.forgetQueues() }
        }
    }

    /// The account is leaving: pending gestures are no longer sent. The audio stays on the iPhone.
    private func forgetQueues() {
        markers?.discardPending()
        UserDefaults.standard.set(false, forKey: Self.queuedKey)
        WhaNotifications.cancel(.momentQueued)
        lastError = nil
        failure = "ok"
        revision += 1
    }

    /// The files to send to the current account; those of another account stay here.
    private func waitingSegments() -> [URL] {
        let owners = JournalAuth.owners(), account = JournalAuth.account
        return closedSegments().filter { url in
            guard !UploadMarker.isSent(url) else { return false }
            // Only one known account: no need to date the files.
            let span = owners.periods.count > 1 ? span(url) : nil
            return owners.allows(from: span?.from, to: span?.to, account: account)
        }
    }

    private func span(_ url: URL) -> (from: Int, to: Int)? {
        let name = url.lastPathComponent
        if let known = spans[name] { return known }
        guard let contents = try? SegmentReader.read(url) else { return nil }
        let from = Int(contents.startDate.timeIntervalSince1970 * 1000)
        spans[name] = (from, from + Int(contents.lastOffsetMs))
        return spans[name]
    }

    private static let realListeningURL = ServerConfig.api.appendingPathComponent("listening")
    private static var listeningURL: URL { debugRedirect(realListeningURL) }
    private var reportingListening = false

    /// Microphone listening time per session (frames, silences included). The server keeps the maximum:
    /// sending the same thing again has no effect. `done` is only called after confirmation.
    func reportListening(_ frames: [UInt32: Int], done: @escaping ([UInt32: Int]) -> Void) {
        let owners = JournalAuth.owners(), account = JournalAuth.account
        let frames = frames.filter { session, count in
            let from = Int(session) * 1000
            return owners.allows(from: from, to: from + Int(Double(count) * BraceletProtocol.frameDurationSeconds * 1000),
                                 account: account)
        }
        let token = token
        guard !token.isEmpty, !frames.isEmpty, !reportingListening else { return }
        reportingListening = true
        var request = URLRequest(url: Self.listeningURL, timeoutInterval: 20)
        request.httpMethod = "PUT"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "sessions": frames.map { ["session": Int($0.key), "frames": $0.value] }])
        Task {
            let response = try? await URLSession.shared.data(for: request).1
            reportingListening = false
            if (response as? HTTPURLResponse)?.statusCode == 200 { done(frames) }
        }
    }

    private static let queuedKey = "whaMarkerQueued"

    /// The confirmation of a double tap, or its wait for lack of network (said once).
    private func announce(before: [BoardMarker], left: [BoardMarker], unreachable: Bool) {
        let defaults = UserDefaults.standard
        if let sent = before.filter({ !left.contains($0) }).last {
            defaults.set(false, forKey: Self.queuedKey)
            WhaNotifications.cancel(.momentQueued)
            WhaNotifications.post(.momentSent(time: sent.date))
        } else if unreachable, !defaults.bool(forKey: Self.queuedKey) {
            defaults.set(true, forKey: Self.queuedKey)
            WhaNotifications.post(.momentQueued)
        }
    }

    private static let realMarkerURL = ServerConfig.api.appendingPathComponent("marker")
    private static var markerURL: URL { debugRedirect(realMarkerURL) }

    /// Retried at every sweep until a 200 reply.
    @discardableResult
    func sendMarkers() -> Task<Void, Never>? {
        let token = token
        guard !token.isEmpty, let markers else { return nil }
        if let markerTask {
            markersAgain = true
            return markerTask
        }
        let owners = JournalAuth.owners(), account = JournalAuth.account
        let mine: (BoardMarker) -> Bool = {
            let at = Int($0.date.timeIntervalSince1970 * 1000)
            return owners.allows(from: at, to: at, account: account)
        }
        guard markers.pending().contains(where: mine) else { return nil }
        var background = UIBackgroundTaskIdentifier.invalid
        let end = {
            if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
            background = .invalid
        }
        background = UIApplication.shared.beginBackgroundTask { end() }
        let task = Task {
            repeat {
                markersAgain = false
                let before = markers.pending().filter(mine)
                var unreachable = false
                await markers.deliver(where: mine) { body in
                    // The account changed during the send: nothing leaves under the old token or towards the new one.
                    guard token == self.token, account == JournalAuth.account else { return nil }
                    var request = URLRequest(url: Self.markerURL, timeoutInterval: 15)
                    request.httpMethod = "POST"
                    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    request.httpBody = body
                    guard let (data, response) = try? await URLSession.shared.data(for: request),
                          let status = (response as? HTTPURLResponse)?.statusCode else { unreachable = true; return nil }
                    return (status, data)
                }
                if account == JournalAuth.account {
                    announce(before: before, left: markers.pending().filter(mine), unreachable: unreachable)
                }
            } while markersAgain
            markerTask = nil
            end()
        }
        markerTask = task
        return task
    }

    /// One segment of the voice reading, right away and in the foreground, outside the normal queue: the server
    /// computes the voice print on it without waiting for the rest. Proven received by the same SHA-256 as usual.
    /// Detected music rejects the take instead of waiting for it; the filter's other waits are ignored
    /// (the server has the last word on quality).
    func uploadForVoice(name: String) async -> VoiceUpload {
        let token = token, account = JournalAuth.account
        guard let url = closedSegments().first(where: { $0.lastPathComponent == name }) else { return .missing }
        if UploadMarker.isSent(url) { return .sent }
        guard !token.isEmpty else { return .later }
        if await musicFilter?.check(url) == .removed { return .music }
        guard let data = try? Data(contentsOf: url) else { return .missing }
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        var request = URLRequest(url: Self.base.appendingPathComponent(name), timeoutInterval: 60)
        request.httpMethod = "PUT"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(hash, forHTTPHeaderField: "X-SHA256")
        let background = UIApplication.shared.beginBackgroundTask()
        defer { UIApplication.shared.endBackgroundTask(background) }
        guard let (body, response) = try? await URLSession.shared.upload(for: request, from: data),
              (response as? HTTPURLResponse)?.statusCode == 200,
              (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["sha256"] as? String == hash,
              // The account may have changed during the send.
              token == self.token, account == JournalAuth.account else { return .later }
        UploadMarker.markSent(url, protection: RecordingStore.protection)
        lastSuccess = Date()
        revision += 1
        return .sent
    }

    func sweep() {
        sendMarkers()
        let waiting = waitingSegments()
        pending = waiting.count
        let token = token
        guard !token.isEmpty else { lastError = "Sign in to send your recordings."; return }
        guard !sweeping, !waiting.isEmpty else { return }
        #if DEBUG
        // Simulated offline: a background session waits for the network instead of failing; so no task is created.
        if Self.simOffline { return }
        #endif
        sweeping = true
        let account = JournalAuth.account
        Task {
            let running = Set(await session.allTasks.filter { $0.state == .running || $0.state == .suspended }
                .compactMap(\.taskDescription))
            // Newest first (fresh speech does not wait for the backlog), a few at a time; the rest
            // leaves as confirmations come in. The very latest gets one extra slot when the backlog takes them all.
            var free = max(0, 4 - running.count)
            if free == 0, running.count < 6, let newest = waiting.first, !running.contains(newest.lastPathComponent) {
                free = 1
            }
            var rewritten = false
            for url in waiting.filter({ !running.contains($0.lastPathComponent) }) {
                guard free > 0 else { break }
                let decision = await musicFilter?.check(url) ?? .send
                if decision == .offline { break }
                // Another account since the start of this pass: the next one will sort again.
                if token != self.token || account != JournalAuth.account { break }
                if decision == .removed { rewritten = true }
                guard decision == .send, let data = try? Data(contentsOf: url) else { continue }
                free -= 1
                var request = URLRequest(url: Self.base.appendingPathComponent(url.lastPathComponent))
                request.httpMethod = "PUT"
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                request.setValue(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
                                 forHTTPHeaderField: "X-SHA256")
                let task = session.uploadTask(with: request, fromFile: url)
                task.taskDescription = url.lastPathComponent
                task.resume()
            }
            sweeping = false
            if rewritten {
                // The kept parts leave right away.
                revision += 1
                sweep()
            }
        }
    }

    private func finished(_ task: URLSessionTask, error: Error?) {
        let body = responses.removeValue(forKey: task.taskIdentifier) ?? Data()
        guard let name = task.taskDescription else { return }
        let status = (task.response as? HTTPURLResponse)?.statusCode
        let acknowledged = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["sha256"] as? String
        if error == nil, status == 200, acknowledged != nil,
           acknowledged == task.originalRequest?.value(forHTTPHeaderField: "X-SHA256") {
            if let url = closedSegments().first(where: { $0.lastPathComponent == name }) {
                UploadMarker.markSent(url, protection: RecordingStore.protection)
            }
            lastSuccess = Date()
            lastError = nil
            failure = "ok"
            revision += 1
            sweep()
            HealthMonitor.shared.refreshIfDue()  // the app is awake: a chance to check the rest
        } else {
            // No immediate retry: the next sweep (timer, new segment, return to the app) takes care of it.
            switch status {
            case 401: lastError = "The server refused the sign-in."
            case 507: lastError = "The server disk is full: files stay on the iPhone."
            case .some(let code): lastError = "Upload refused (code \(code))."
            case nil: lastError = error?.localizedDescription ?? "The server cannot be reached."
            }
            switch status {
            case 401: failure = "refused_key"
            case 507: failure = "disk_full"
            case .some: failure = "refused"
            case nil: failure = "unreachable"
            }
            pending = waitingSegments().count
        }
    }
}

extension Uploader: URLSessionDataDelegate {
    nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        MainActor.assumeIsolated { responses[dataTask.taskIdentifier, default: Data()].append(data) }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        MainActor.assumeIsolated { finished(task, error: error) }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        MainActor.assumeIsolated {
            backgroundCompletion?()
            backgroundCompletion = nil
        }
    }
}
