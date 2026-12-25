import BackgroundTasks
import BraceletCore
import UIKit
import UserNotifications

/// Sync monitoring: reads the state kept by the server, shown in the settings only.
/// No banner and no notification.
@MainActor
final class HealthMonitor: ObservableObject {
    static let shared = HealthMonitor()
    nonisolated static let taskIdentifier = (Bundle.main.bundleIdentifier ?? "com.example.bracelet") + ".health"
    /// When uploading a segment wakes the app.
    private static let opportunisticInterval: TimeInterval = 15 * 60

    @Published private(set) var state: HealthState
    var problems: [HealthReport.Problem] { state.problems(at: Date()) }

    private static let stateKey = "healthState"
    private var lastAttempt: Date?
    private var running: Task<Void, Never>?
    private let sample: Bool

    private init() {
        #if DEBUG
        if DebugOptions.sampleData {
            // No request and no notification with sample data.
            sample = true
            var state = HealthState()
            state.succeeded(SampleHealth.report)
            self.state = state
            return
        }
        #endif
        sample = false
        // An alert posted by a previous version is removed.
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["health-problem"])
        state = Self.load(HealthState.self, Self.stateKey) ?? HealthState()
    }

    /// The state read belonged to the account that is leaving.
    func reset() {
        guard !sample else { return }
        state = HealthState()
        lastAttempt = nil
        UserDefaults.standard.removeObject(forKey: Self.stateKey)
    }

    func refresh() async {
        guard !sample else { return }
        if let running { return await running.value }
        let task = Task { await fetch() }
        running = task
        await task.value
        running = nil
    }

    /// Called when the app is woken for something else (upload confirmed), at most every 15 minutes.
    func refreshIfDue() {
        guard !sample, lastAttempt.map({ Date().timeIntervalSince($0) >= Self.opportunisticInterval }) ?? true else { return }
        lastAttempt = Date()
        var background = UIBackgroundTaskIdentifier.invalid
        let end = {
            if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
            background = .invalid
        }
        background = UIApplication.shared.beginBackgroundTask { end() }
        Task {
            await refresh()
            end()
        }
    }

    /// Asks iOS for a wake-up, in 30 minutes at the earliest. It may come much later, or never.
    func scheduleBackgroundRefresh() {
        guard !sample else { return }
        let request = BGAppRefreshTaskRequest(identifier: Self.taskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 30 * 60)
        do { try BGTaskScheduler.shared.submit(request) }
        catch { NSLog("wha health schedule error: %@", String(describing: error)) }
    }

    private func fetch() async {
        // Neither account nor key: nothing to ask.
        let key = JournalAuth.token(.read)
        guard !key.isEmpty else { return }
        lastAttempt = Date()
        do {
            let report = try await RemoteConversationSource().health()
            guard key == JournalAuth.token(.read) else { return }
            state.succeeded(HealthState.checkedStale(report, at: Date()))
        } catch let error as HealthFetchError {
            if Task.isCancelled || key != JournalAuth.token(.read) { return }
            state.failed(error, at: Date())
        } catch {
            return
        }
        guard key == JournalAuth.token(.read) else { return }
        Self.save(state, Self.stateKey)
    }

    private static func load<T: Decodable>(_ type: T.Type, _ key: String) -> T? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }

    private static func save<T: Encodable>(_ value: T, _ key: String) {
        if let data = try? JSONEncoder().encode(value) { UserDefaults.standard.set(data, forKey: key) }
    }
}

#if DEBUG
/// `-sampleData -sampleHealth`: a sample problem, for screenshots. Without the latter, all is well.
enum SampleHealth {
    static var report: HealthReport {
        let today = { SampleConversationSource.date(hour: $0, minute: $1) }
        let late = DebugOptions.has("-sampleHealth")
        let lastExport = late ? today(16, 0).addingTimeInterval(-23 * 3600) : today(10, 51)
        return HealthReport(
            checkedAt: today(16, 28),
            problems: late ? [.init(code: "export_late", message: "Mac export is late: no success since yesterday",
                                    since: today(14, 5))] : [],
            lastExport: lastExport, lastSegment: today(16, 27), lastTranscription: today(16, 26),
            lastOverview: today(9, 20), sources: ["mail": lastExport, "notes": today(9, 52)])
    }
}
#endif
