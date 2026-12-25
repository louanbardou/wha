import BraceletCore
import Foundation
import UserNotifications

/// Local notifications. No remote notification service.
enum WhaNotifications {
    static let resumeRequested = Notification.Name("whaResumeRequested")
    static let resumeAction = "wha-resume"
    private static let pauseCategory = "wha-paused"
    private static let latchKey = "whaLowBatteryAnnounced"
    /// A short interruption (another room) does not deserve an alert.
    static let disconnectDelay: TimeInterval = 10 * 60
    /// Rescheduled at each message from the band: it only shows if the app goes quiet.
    static let silenceDelay: TimeInterval = 45 * 60

    static var identifiers: [String] {
        [WhaNotice.paused(until: .distantPast), .momentQueued, .bluetoothOff, .disconnected, .lowBattery(percent: 0),
         .momentSent(time: .distantPast), .silent, .unpaired, .resumed, .music].map(\.identifier)
    }

    static func register() {
        let resume = UNNotificationAction(identifier: resumeAction, title: "Resume now", options: [.foreground])
        UNUserNotificationCenter.current().setNotificationCategories(
            [UNNotificationCategory(identifier: pauseCategory, actions: [resume], intentIdentifiers: [])])
    }

    static func requestAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func request(_ notice: WhaNotice, after delay: TimeInterval = 0) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.body = notice.body()
        content.sound = .default
        #if DEBUG
        if WhaSample.screen != nil { content.sound = nil }  // Tests stay silent.
        #endif
        if case .paused = notice { content.categoryIdentifier = pauseCategory }
        let trigger = delay > 0 ? UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false) : nil
        return UNNotificationRequest(identifier: notice.identifier, content: content, trigger: trigger)
    }

    #if DEBUG
    /// What was requested, for the simulated band scenarios.
    static var posted: [String] = []
    #endif

    static func post(_ notice: WhaNotice, after delay: TimeInterval = 0) {
        // Simple version: nothing about task sends.
        if WhaSimple.enabled {
            if notice.identifier == WhaNotice.momentQueued.identifier { return }
            if case .momentSent = notice { return }
        }
        #if DEBUG
        posted.append(notice.identifier)
        #endif
        UNUserNotificationCenter.current().add(request(notice, after: delay))
    }

    private static let whyKey = "whaWhy"

    /// The current reason: announced once, removed as soon as it goes away. `nil`: all is well.
    /// Out of range, Bluetooth, pause and pairing lost already have their own message.
    static func why(_ cause: DowntimeCause?, music: Bool, notSending: Bool, defaults: UserDefaults = .standard) {
        let found: (key: String, notice: WhaNotice, delay: TimeInterval)?
        switch cause {
        case .charging?: found = ("charging", .notRecording(.charging), 5 * 60)
        case .stoppedByUser?: found = ("stopped", .notRecording(.stoppedByUser), 5 * 60)
        case .boardOff?: found = ("off", .notRecording(.boardOff), 2 * 60)
        case .memoryFull?: found = ("full", .notRecording(.memoryFull), 0)
        default:
            if music { found = ("music", .music, 2 * 60) }
            else if notSending { found = ("sending", .notSending, 30 * 60) }
            else { found = nil }
        }
        guard (found?.key ?? "") != (defaults.string(forKey: whyKey) ?? "") else { return }
        defaults.set(found?.key ?? "", forKey: whyKey)
        cancel(.music)   // same identifier for all reasons
        if let found { post(found.notice, after: found.delay) }
    }

    static func cancel(_ notice: WhaNotice) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [notice.identifier])
        center.removeDeliveredNotifications(withIdentifiers: [notice.identifier])
    }

    static func battery(percent: Int?, onPower: Bool, defaults: UserDefaults = .standard) {
        var latch = LowBatteryLatch(announced: defaults.bool(forKey: latchKey))
        let announce = latch.note(percent: percent, onPower: onPower)
        defaults.set(latch.announced, forKey: latchKey)
        if announce, let percent { post(.lowBattery(percent: percent)) }
        if onPower { cancel(.lowBattery(percent: 0)) }
    }
}
