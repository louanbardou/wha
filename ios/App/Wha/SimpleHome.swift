import BraceletCore
import SwiftUI
import UIKit
import UserNotifications

/// The simple version: a single screen, without scrolling, three onboarding steps.
enum WhaSimple {
    static let key = "whaSimple"

    /// `-whaSimple yes|no` wins. The sample screens (`-wha`) keep the older interface without it.
    /// Otherwise: simple.
    static var enabled: Bool {
        #if DEBUG
        if let value = DebugOptions.value(after: "-whaSimple") { return value == "yes" }
        return UserDefaults.standard.object(forKey: key) as? Bool ?? true
        #else
        return UserDefaults.standard.object(forKey: key) as? Bool ?? true
        #endif
    }
}

struct SimpleHome: View {
    private static var askedForAgent = false
    @EnvironmentObject private var store: WhaStore
    @EnvironmentObject private var bracelet: BraceletManager
    @Environment(\.scenePhase) private var scenePhase
    @State private var screen: SimpleScreen?
    @StateObject private var chat = ChatModel()
    @State private var alertsOff = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        WithBandFace { face, now in
            VStack(alignment: .leading, spacing: 12) {
                header
                // Always the same screen: the conversation opens just above the bar.
                statusCard(face, now)
                if chat.turns.isEmpty {
                    // "Today" only appears if there is something in it.
                    if screen?.recap.flatMap({ $0.ready && !$0.events.isEmpty ? true : nil }) == true { recapCard.layoutPriority(1) }
                    Spacer(minLength: 0)
                    // Only if something is left to do.
                    if alertsOff { row("Alerts are off", action: "Turn on") { turnAlertsOn() } }
                    if screen != nil && !voiceOn && !voicePending { row("Your voice isn’t set up", action: "Set up") { store.path.append(.voice) } }
                    // No key, or a key the agent has never used: a single gesture.
                    if let muse = screen?.muse, !muse.connected || muse.last_access_ms == nil {
                        row("Your agent isn’t connected", action: "Connect") { store.path.append(.agent) }
                    }
                } else {
                    Spacer(minLength: 0)
                    miniChat.layoutPriority(1)
                }
                AskBar(chat: chat, placeholder: "Ask a question", enabled: store.online,
                       submit: ask, stop: { chat.stop(store: store) })
            }
            .padding(.horizontal, 20).padding(.top, 6).padding(.bottom, 6)
        }
        .whaScreen()
        .task(id: scenePhase == .active) {
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
                alertsOff = !store.isSample && (status == .denied || status == .notDetermined)
                await refresh()
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    /// Without permission, no "it is no longer recording" alert can be shown.
    private func turnAlertsOn() {
        Task {
            if await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .notDetermined {
                WhaNotifications.requestAuthorization()
            } else if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                await UIApplication.shared.open(url)
            }
        }
    }

    private func ask(_ text: String) {
        guard !chat.busy else { return }
        chat.ask(text, store: store)
    }

    /// Mini chat: the height of the messages, then scrolling inside the box only.
    private var miniChat: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Button { chat.close(store: store) } label: {
                    Image(systemName: "xmark").foregroundStyle(Wha.muted).frame(width: 44, height: 36)
                }
                .accessibilityLabel("Close").accessibilityIdentifier("closeAnswer")
            }
            ViewThatFits(in: .vertical) {
                messages.fixedSize(horizontal: false, vertical: true)
                ScrollView { messages }.defaultScrollAnchor(.bottom)
            }
        }
        .whaCard(radius: 16)
        .accessibilityElement(children: .contain).accessibilityIdentifier("answer")
    }

    private var messages: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(chat.turns) { turn in
                Text(turn.question).font(Wha.font(15))
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Wha.accent.opacity(0.22), in: RoundedRectangle(cornerRadius: 14))
                    .frame(maxWidth: .infinity, alignment: .trailing).padding(.leading, 40)
                Group {
                    if let exchange = turn.exchange {
                        Text(SafeAnswer.attributed(exchange.answer)).textSelection(.enabled)
                    } else if let error = turn.error {
                        Text(error).foregroundStyle(Wha.flame)
                    } else if turn.stopped {
                        Text("Stopped.").foregroundStyle(Wha.muted)
                    } else {
                        HStack(spacing: 8) { ProgressView().tint(Wha.accent); Text("Looking…").foregroundStyle(Wha.muted) }
                    }
                }
                .font(Wha.font(15)).lineSpacing(3).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 14).padding(.bottom, 14)
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 0) {
                Text("Welcome back").font(Wha.font(14)).foregroundStyle(Wha.muted)
                if !store.displayName.isEmpty {
                    Text(store.displayName).font(Wha.font(28, 600)).lineLimit(1).minimumScaleFactor(0.6)
                }
            }
            .accessibilityElement(children: .combine).accessibilityIdentifier("greeting")
            Spacer()
            Menu {
                Button("My voice") { store.path.append(.voice) }
                Button("My agent") { store.path.append(.agent) }
                Button("Account") { store.path.append(.account) }
            } label: {
                Image(systemName: "ellipsis.circle").font(.system(size: 24)).foregroundStyle(Wha.accent)
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("Account").accessibilityIdentifier("simpleMenu")
        }
    }

    /// The band in the middle, the state and battery in large below.
    /// The percentage is already at the top: it is not repeated in the state.
    private static func status(_ condition: BandCondition, _ now: Date) -> String {
        switch condition {
        case .low: return "Listening"
        case .charging: return "Charging"
        default: return condition.title(now: now)
        }
    }

    private func statusCard(_ face: BandFace, _ now: Date) -> some View {
        VStack(spacing: 8) {
            gauge(face)
            HStack(spacing: 8) {
                Circle().fill(face.condition.isActive ? Wha.accent : Wha.muted).frame(width: 9, height: 9)
                Text(Self.status(face.condition, now)).font(Wha.font(19, 600)).accessibilityIdentifier("status")
            }
            if let detail = face.condition.detail() {
                Text(detail).font(Wha.font(13)).foregroundStyle(Wha.muted).lineLimit(2).multilineTextAlignment(.center)
            }
            // A single button, only when there is something to do.
            switch face.condition {
            case .paused:
                Button("Resume now") { BandControls.resume(bracelet, store) }.buttonStyle(WhaPrimaryStyle())
            case .pairingLost, .notPaired:
                Button("Pair the band") {
                    if !store.isSample && face.condition == .pairingLost { bracelet.forgetDevice() }
                    store.path.append(.pairBand)
                }
                .buttonStyle(WhaPrimaryStyle())
            default: EmptyView()
            }
        }
        .frame(maxWidth: .infinity)
    }

    /// The battery: its name and percentage, then a thin arc, at a distance, above the band.
    private func gauge(_ face: BandFace) -> some View {
        let percent = face.percent
        let low = (percent ?? 100) <= BandCondition.lowThreshold
        let color = low ? Wha.flame : Wha.accent
        let value = Double(percent ?? 0) / 100
        let arc = StrokeStyle(lineWidth: 5, lineCap: .round)
        return VStack(spacing: 6) {
            VStack(spacing: 0) {
                // No measurement: a dash, never a fake "0%".
                Text(percent.map { "\($0)%" } ?? "–").font(Wha.font(24, 600)).foregroundStyle(low ? Wha.flame : Wha.body)
                Text("Battery").font(Wha.font(13)).foregroundStyle(Wha.muted)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(percent.map { "Battery \($0)%" } ?? "Battery level not known yet").accessibilityIdentifier("battery")
            ZStack(alignment: .top) {
                BandImage(width: 64, height: 90, dimmed: face.condition.isPaused)
                    .padding(.top, 20).accessibilityHidden(true)
                Circle().trim(from: 0.5, to: 1).stroke(Wha.line, style: arc)
                    .frame(width: 134, height: 134)
                Circle().trim(from: 0.5, to: 0.5 + 0.5 * value)
                    .stroke(LinearGradient(colors: [color.opacity(0.35), color], startPoint: .leading, endPoint: .trailing), style: arc)
                    .frame(width: 134, height: 134).opacity(percent == nil ? 0 : 1)
            }
            .frame(height: 112, alignment: .top)
        }
        .padding(.top, 4)
    }

    /// Never any scrolling: as many bullets as the screen can show, marked moments first.
    private var recapCard: some View {
        let events = screen?.recap.flatMap { $0.ready ? $0.events : nil } ?? []
        return ViewThatFits(in: .vertical) {
            ForEach([12, 10, 8, 6, 5, 4, 3, 2, 1], id: \.self) { recapContent(Self.pick(events, $0)) }
        }
        .whaCard(radius: 16)
        .accessibilityIdentifier("recap")
    }

    private static func pick(_ events: [SimpleScreen.Recap.Event], _ limit: Int) -> [SimpleScreen.Recap.Event] {
        guard events.count > limit else { return events }
        let ranked = events.indices.sorted { (events[$0].marked ? 1 : 0, $0) > (events[$1].marked ? 1 : 0, $1) }
        return ranked.prefix(limit).sorted().map { events[$0] }
    }

    private func recapContent(_ events: [SimpleScreen.Recap.Event]) -> some View {
        let parts: [(String, [SimpleScreen.Recap.Event])] = [
            ("Morning", events.filter { $0.time < "12:00" }),
            ("Afternoon", events.filter { $0.time >= "12:00" && $0.time < "18:00" }),
            ("Evening", events.filter { $0.time >= "18:00" }),
        ].filter { !$0.1.isEmpty }
        return VStack(alignment: .leading, spacing: 8) {
            Text("Today").font(Wha.font(18, 600))
            ForEach(parts, id: \.0) { title, list in
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(Wha.font(13, 600)).foregroundStyle(Wha.muted)
                    ForEach(Array(list.enumerated()), id: \.offset) { _, event in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("•").font(Wha.font(15, 600)).foregroundStyle(Wha.accent).frame(width: 14)
                            // One bullet, one or two lines at most.
                            Text(event.text).font(Wha.font(15)).foregroundStyle(Wha.body)
                                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func refresh() async {
        if store.isSample { if screen == nil { screen = .sample } ; return }
        await store.voice.sync(refresh: true)
        if let value = try? await SimpleScreen.load() {
            if screen != nil, screen?.muse.last_access_ms == nil, value.muse.last_access_ms != nil { store.show("Your agent is connected.") }
            screen = value
            // Without a connected agent the app makes no sense: going through it is mandatory.
            if !store.isSample, !Self.askedForAgent, value.muse.last_access_ms == nil, store.path.isEmpty { Self.askedForAgent = true; store.path.append(.agent) }
        }
    }

    private var voicePending: Bool {
        switch store.voice.summary { case .sending, .checking, .waitingToSend: return true; default: return false }
    }

    private var voiceOn: Bool { if case .on = store.voice.summary { return true } else { return false } }

    /// What is missing and matters (voice, agent): a coral tint, visible without being aggressive.
    private func row(_ title: String, action: String, run: @escaping () -> Void) -> some View {
        let coral = Color(red: 0.91, green: 0.60, blue: 0.56)
        let label = HStack(spacing: 10) {
            Image(systemName: "exclamationmark.circle").foregroundStyle(coral)
            Text(title).font(Wha.font(15, 600)).lineLimit(1)
        }
        let button = Button(action, action: run).font(Wha.font(15, 600)).foregroundStyle(coral).lineLimit(1)
            .padding(.horizontal, 16).frame(minHeight: 36).background(coral.opacity(0.18), in: Capsule())
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { label; Spacer(); button }
            VStack(spacing: 8) { label.frame(maxWidth: .infinity, alignment: .leading); button.frame(maxWidth: .infinity, alignment: .trailing) }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(coral.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(coral.opacity(0.35)))
    }
}

/// GET /bracelet/api/screen, POST erase and undo (server/agent/APP_CONTRACT.md).
struct SimpleScreen: Decodable {
    struct Muse: Decodable { var connected: Bool; var last_access_ms: Double? }
    struct Command: Decodable, Identifiable {
        var id: String
        var kind: String
        var at_ms: Double
        var state: String
        var undo_until_ms: Double?
        var label: String {
            let name = ["erase": "Erased", "delete": "Voice erase", "future": "Voice pause", "memo": "Memo marked", "resume": "Resume"][kind] ?? kind
            return name + (["test": " (test, nothing changed)", "needs_confirmation": " (to confirm)", "undone": " (undone)", "gone": " (for good)"][state] ?? "")
        }
    }
    struct Recap: Decodable {
        struct Event: Decodable { var time: String; var text: String; var marked: Bool }
        var ready: Bool
        var events: [Event]
    }
    var muse: Muse
    var commands: [Command]
    var recap: Recap?

    /// Sample data: no network.
    static var sample: SimpleScreen {
        let now = Date().timeIntervalSince1970 * 1000
        return SimpleScreen(
            muse: .init(connected: false, last_access_ms: nil),
            commands: [.init(id: "e2", kind: "memo", at_ms: now - 3_600_000, state: "done", undo_until_ms: nil),
                       .init(id: "e1", kind: "erase", at_ms: now - 9_000_000, state: "done", undo_until_ms: now + 3_600_000)],
            recap: .init(ready: true, events: [.init(time: "09:10", text: "Demo moved to Friday, 10 am.", marked: false),
                                               .init(time: "12:30", text: "Sam starts the new job in March.", marked: false),
                                               .init(time: "16:05", text: "Saturday train: 8:14, central station.", marked: false),
                                               .init(time: "19:40", text: "Parents arrive Sunday, two nights.", marked: false)]))
    }

    private static func request(_ path: String) throws -> URLRequest {
        let key = JournalAuth.token(.read)
        guard !key.isEmpty, let url = URL(string: ServerConfig.api.absoluteString + "/" + path) else { throw URLError(.userAuthenticationRequired) }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        return request
    }

    private static func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }

    static func load() async throws -> SimpleScreen {
        try JSONDecoder().decode(SimpleScreen.self, from: await send(request("screen")))
    }

    static func post(_ path: String, _ body: [String: Any]) async throws {
        var request = try request(path)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        _ = try await send(request)
    }
}
