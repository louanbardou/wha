import BraceletCore
import SwiftUI
import UIKit
import UserNotifications

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    private(set) var bracelet: BraceletManager!

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Created right at launch (even in the background) for CoreBluetooth state restoration.
        bracelet = BraceletManager()
        UNUserNotificationCenter.current().delegate = self
        WhaNotifications.register()
        return true
    }

    /// App on screen: the wha. alerts are shown, the others stay silent.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let id = notification.request.identifier
        return WhaNotifications.identifiers.contains(id) ? [.banner, .list, .sound] : []
    }

    /// "Resume now" on the pause notification. The app opens: the screen performs the resume.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if response.actionIdentifier == WhaNotifications.resumeAction { resumePending = true }
        deliverResume()
        completionHandler()
    }

    /// Stays true until the screen is ready (launched from the notification).
    private(set) var resumePending = false

    func deliverResume() {
        guard resumePending else { return }
        Task { @MainActor in
            // The Bluetooth link can take a few seconds after a cold launch.
            for _ in 0..<20 where resumePending {
                if bracelet.pauseBand(seconds: 0) { resumePending = false; break }
                try? await Task.sleep(for: .seconds(0.5))
            }
            if resumePending {
                resumePending = false
                NotificationCenter.default.post(name: WhaNotifications.resumeRequested, object: nil)
            }
        }
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == Uploader.sessionIdentifier else { return completionHandler() }
        bracelet.uploader.backgroundCompletion = completionHandler
    }
}

@main
struct BraceletApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var store = BraceletApp.makeStore()

    private static func makeStore() -> WhaStore {
        if let sample = WhaSample.store() { return sample }
        let remote = RemoteConversationSource()
        return WhaStore(source: remote, sender: remote)
    }

    var body: some Scene {
        WindowGroup {
            WhaRoot()
                .environmentObject(store)
                .environmentObject(delegate.bracelet)
                .environmentObject(delegate.bracelet.uploader)
                .environmentObject(delegate.bracelet.musicFilter)
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                delegate.bracelet.appBecameActive()
                store.appReturned()
            case .background:
                store.appLeft()
                HealthMonitor.shared.scheduleBackgroundRefresh()
            default: break
            }
        }
        .backgroundTask(.appRefresh(HealthMonitor.taskIdentifier)) {
            await HealthMonitor.shared.scheduleBackgroundRefresh()  // the next one first
            await delegate.bracelet.uploader.sendMarkers()?.value
            await HealthMonitor.shared.refresh()
        }
    }
}
