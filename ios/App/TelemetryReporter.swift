import BraceletCore
import Foundation
import UIKit

/// Keeps the band readings on the iPhone and sends them to the wha. account. Nothing is collected without an account or
/// without consent: enabled by default for the developer account, otherwise through Settings > Privacy.
@MainActor
final class TelemetryReporter {
    static let consentKey = "whaDiagnostics"

    static var enabled: Bool {
        let d = UserDefaults.standard
        return d.object(forKey: consentKey) as? Bool ?? d.bool(forKey: "whaDeveloper")
    }

    private enum Keys {
        static let owner = "teleOwner", alive = "teleAlive", boot = "teleBoot", ready = "teleReady"
    }

    private var queue = TelemetryQueue(url: URL.applicationSupportDirectory.appendingPathComponent("telemetry.jsonl"),
                                       protection: .completeUntilFirstUserAuthentication)
    private var last: TelemetryRecord?
    private var cut: (why: String, since: Int)?
    private var sending = false
    private var lastAttempt = Date.distantPast
    private var client: AccountClient {
        #if DEBUG
        if Uploader.simOffline { return AccountClient(base: URL(string: "http://127.0.0.1:9/sync")!) }
        #endif
        return AccountClient()
    }
    private let defaults = UserDefaults.standard

    init() {
        // The connection was good when the app stopped: the interruption dates from the last sign of life.
        let alive = defaults.integer(forKey: Keys.alive)
        if defaults.bool(forKey: Keys.ready), alive > 0 {
            let restarted = abs(Self.bootTime() - defaults.integer(forKey: Keys.boot)) > 60
            cut = (restarted ? "phone_restarted" : "app_restarted", alive)
        }
        defaults.set(Self.bootTime(), forKey: Keys.boot)
    }

    private static func bootTime() -> Int {
        var value = timeval()
        var size = MemoryLayout<timeval>.stride
        return sysctlbyname("kern.boottime", &value, &size, nil, 0) == 0 ? Int(value.tv_sec) : 0
    }

    /// The connection has just dropped.
    func linkLost(bluetoothOff: Bool) {
        cut = (bluetoothOff ? "bluetooth_off" : "link_lost", Int(Date().timeIntervalSince1970))
    }

    func note(_ sample: TelemetryRecord) {
        let owner = defaults.string(forKey: "whaEmail") ?? ""
        // Another account, sign-out or consent withdrawn: nothing that is waiting goes anywhere else.
        if owner != (defaults.string(forKey: Keys.owner) ?? "") || !Self.enabled {
            if !queue.records.isEmpty { queue.clear() }
            defaults.set(owner, forKey: Keys.owner)
            last = nil
        }
        guard Self.enabled, !owner.isEmpty else { return }
        var record = sample
        let now = Int(Date().timeIntervalSince1970)
        record.at = now
        if record.link == "ready", let cut {
            record.cut = cut.why
            record.awaySeconds = max(now - cut.since, 0)
            self.cut = nil
        }
        defaults.set(now, forKey: Keys.alive)
        if defaults.bool(forKey: Keys.ready) != (record.link == "ready") { defaults.set(record.link == "ready", forKey: Keys.ready) }
        if let reason = record.reason(after: last) {
            record.why = last == nil ? "launch" : reason
            last = record
            queue.append(record)
        }
        flush()
    }

    /// Every 5 min, or as soon as a batch is full; one send at a time.
    private func flush() {
        let wait: TimeInterval = queue.records.count >= TelemetryQueue.batch ? 15 : 300
        guard !sending, !queue.records.isEmpty, Date().timeIntervalSince(lastAttempt) >= wait,
              let token = WhaKeychain.read() else { return }
        sending = true
        lastAttempt = Date()
        let batch = queue.next
        let owner = defaults.string(forKey: Keys.owner)
        let device = UIDevice.current.model, app = WhaStore.appVersion
        let task = UIApplication.shared.beginBackgroundTask()
        Task {
            do {
                try await client.sendTelemetry(batch, token: token, device: device, app: app)
                if owner == defaults.string(forKey: Keys.owner) { queue.remove(batch) }
            } catch {
                // Kept: new attempt on the next pass.
            }
            sending = false
            UIApplication.shared.endBackgroundTask(task)
        }
    }

    #if DEBUG
    /// For end-to-end tests: send now, without waiting the 5 minutes.
    func debugFlush() {
        lastAttempt = .distantPast
        flush()
    }

    var debugQueueCount: Int { queue.records.count }
    #endif
}
