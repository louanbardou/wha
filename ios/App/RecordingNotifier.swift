import UserNotifications

/// Only warns about a problem: nothing is shown while recording goes well.
/// Strictly local notification: no remote notification service.
enum RecordingNotifier {
    private static let identifier = "recording-active"

    static func requestAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func isDenied() async -> Bool {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied
    }

    static func showFailure(_ body: String) {
        let content = UNMutableNotificationContent()
        content.title = "Wha stopped listening"
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "recording-failed", content: content, trigger: nil))
    }

    static func clear() {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [identifier])
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [identifier])
    }
}
