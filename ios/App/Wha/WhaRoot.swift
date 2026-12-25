import BraceletCore
import SwiftUI
import UIKit

struct WhaRoot: View {
    @EnvironmentObject private var store: WhaStore
    @EnvironmentObject private var bracelet: BraceletManager
    @EnvironmentObject private var musicFilter: MusicFilter
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack(alignment: .bottom) {
            if store.onboarded {
                NavigationStack(path: $store.path) {
                    Group { if WhaSimple.enabled { SimpleHome() } else { TodayView() } }
                        .navigationDestination(for: WhaRoute.self) { destination($0) }
                }
            } else {
                NavigationStack(path: $store.onboarding) {
                    WelcomeView()
                        .navigationDestination(for: OnboardingStep.self) { OnboardingView(step: $0) }
                }
            }
            if let toast = store.toast {
                WhaToast(text: toast.text, action: toast.action) { store.undoDelete() }
                    .padding(.horizontal, 22).padding(.bottom, 80)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: store.toast)
        .background((store.onboarded ? Wha.background : Wha.black).ignoresSafeArea())
        .environment(\.conversationSource, store.source)
        .environment(\.museSender, store.sender)
        .environment(\.openSettingsTab) { store.path = store.developer ? [.band, .help, .advanced] : [.band, .help] }
        .tint(Wha.accent)
        .preferredColorScheme(.dark)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        // Music on a speaker: followed while the app is visible.
        .task(id: [scenePhase == .active, musicFilter.enabled]) {
            if scenePhase == .active, !store.isSample { await musicFilter.watch() }
        }
        // The developer flag decides which token opens the journal; waiting sentences are sent again.
        .task(id: [scenePhase == .active, store.online]) {
            guard scenePhase == .active, !store.isSample else { return }
            let uploader = bracelet.uploader
            store.voice.uploadSegment = { await uploader.uploadForVoice(name: $0) }
            await store.refreshDeveloper()
            while !Task.isCancelled {
                await store.voice.sync()
                await musicFilter.refreshVerdicts()   // at most once an hour
                try? await Task.sleep(for: .seconds(60))
            }
        }
        .onChange(of: scenePhase) { _, phase in if phase != .active { store.flushDeletions() } }
        // The resume requested from the notification did not succeed: say so.
        .onReceive(NotificationCenter.default.publisher(for: WhaNotifications.resumeRequested)) { _ in
            store.show("Bring your band closer to your phone.")
        }
        .onAppear { WhaSample.open(in: store) }
    }

    @ViewBuilder
    private func destination(_ route: WhaRoute) -> some View {
        switch route {
        case .band: if !WhaSimple.enabled { BandView() }
        case .streak: StreakView()
        case .recordings: ConversationsView()
        case .moment(let conversation, let day): MomentView(conversation: conversation, day: day)
        case .block(let card, let day): RecordingBlockView(card: card, day: day)
        case .privacy: PrivacyView()
        case .account: AccountView()
        case .subscription: SubscriptionView()
        case .help: if WhaSimple.enabled { AccountView() } else { HelpView() }
        case .notListening: NotListeningView()
        case .pairAgain: PairAgainView()
        case .pairBand: PairView(standalone: true) { store.path.removeLast() }
        case .agent: AgentView(standalone: true) { if WhaSimple.enabled { store.path.removeAll() } else { store.path.removeLast() } }
        case .voice: VoiceView(voice: store.voice, standalone: true, back: { store.path.removeLast() },
                               done: { store.path.removeLast(); if WhaSimple.enabled { store.path.append(.agent) } })
        case .advanced: AdvancedView()
        case .about: AboutView()
        }
    }
}

/// The older settings (sensitivity, music, diagnostics, margin, stop): not in the design, kept here.
struct AdvancedView: View {
    @EnvironmentObject private var store: WhaStore

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            WhaBack(title: "Help") { store.path.removeLast() }.padding(.horizontal, 22)
            SettingsView()
        }
        .whaScreen(Theme.background)
    }
}

/// The navigation bar is hidden: the swipe back from the edge stays allowed.
extension UINavigationController: @retroactive UIGestureRecognizerDelegate {
    override open func viewDidLoad() {
        super.viewDidLoad()
        interactivePopGestureRecognizer?.delegate = self
    }

    public func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool { viewControllers.count > 1 }
}
