import BraceletCore
import SwiftUI
import UIKit

/// Welcome
struct WelcomeView: View {
    @EnvironmentObject private var store: WhaStore

    var body: some View {
        ZStack(alignment: .bottom) {
            VStack(spacing: 24) {
                BandImage(width: 260, height: 180)
                Text("wha.").font(Wha.font(56, 700, relativeTo: .largeTitle)).foregroundStyle(Wha.text)
                Text("What you hear becomes tasks that your agent completes.")
                    .font(Wha.font(18)).foregroundStyle(Wha.muted).multilineTextAlignment(.center)
            }
            .padding(.horizontal, 30).frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .combine).accessibilityIdentifier("welcomeArt")
            VStack(spacing: 14) {
                Button { store.onboarding.append(.signUp) } label: { Text("Create account").bigButton() }.buttonStyle(WhaPrimaryStyle())
                WhaQuietButton(title: "I already have an account") { store.onboarding.append(.signIn) }
            }
            .padding(.horizontal, 22).padding(.bottom, 10)
        }
        .whaScreen(Wha.black)
    }
}

struct OnboardingView: View {
    @EnvironmentObject private var store: WhaStore
    let step: OnboardingStep

    var body: some View {
        switch step {
        case .signUp: SignUpView()
        case .signIn: SignInView()
        case .pair: PairView(standalone: false) { store.onboarding.append(WhaSimple.enabled ? .voice : .doubleTap) }
        case .doubleTap: TapView(taps: 2) { store.onboarding.append(.tripleTap) }
        case .tripleTap: TapView(taps: 3) { store.onboarding.append(.voice) }
        case .voice: VoiceView(voice: store.voice, standalone: false, back: { back(store) }) { store.onboarding.append(.agent) }
        case .agent: AgentView(standalone: false) { if WhaSimple.enabled { store.finishOnboarding() } else { store.onboarding.append(.computer) } }
        case .computer: ComputerView()
        case .sent: SentView()
        }
    }
}

@MainActor private func back(_ store: WhaStore) { if !store.onboarding.isEmpty { store.onboarding.removeLast() } }

/// Create your account
struct SignUpView: View {
    @EnvironmentObject private var store: WhaStore
    @State private var email = ""
    @State private var password = ""
    @State private var invite = ""
    @State private var busy = false
    @State private var error: String?
    @State private var consent = false

    var body: some View {
        WhaPage(back: "Back", step: WhaSimple.enabled ? nil : "1 of 3", onBack: { back(store) }) {
            if WhaSimple.enabled {
                SimpleTitle("Create account", "You need an invitation code.")
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    WhaTitle(text: "Create your account", size: 32)
                    Text("One account for your band and your agent.").font(Wha.font(16)).foregroundStyle(Wha.muted)
                }
            }
            WhaField(label: "Email", text: $email, id: "email").keyboardType(.emailAddress).textContentType(.emailAddress)
            WhaField(label: "Password", text: $password, placeholder: "At least 10 characters", secure: true, id: "password")
                .textContentType(store.isSample ? nil : .newPassword)
            WhaField(label: "Invitation code", text: $invite, placeholder: "Enter your code", id: "invite")
            if !WhaSimple.enabled {
                Text("wha. is invitation only. No code yet? Ask the person who gave you your band.")
                    .font(Wha.font(14)).lineSpacing(3).foregroundStyle(Wha.muted)
            }
            if let error { Text(error).font(Wha.font(14)).foregroundStyle(Wha.flame).accessibilityIdentifier("error") }
        } footer: {
            // Required by the account service.
            Text("By continuing you accept the [terms](\(WhaLinks.terms)) and the [privacy policy](\(WhaLinks.privacy)).")
                .font(Wha.font(13)).foregroundStyle(Wha.muted).tint(Wha.accent)
            Button { consent = true } label: { if busy { ProgressView().tint(Wha.onAccent) } else { Text("Continue").bigButton() } }
                .buttonStyle(WhaPrimaryStyle())
                .disabled(busy || email.isEmpty || password.isEmpty || invite.isEmpty)
        }
        .sheet(isPresented: $consent) { ConsentSheet(agree: submit) }
    }

    private func submit() {
        busy = true; error = nil
        Task {
            do {
                try await store.signUp(email: email, password: password, invite: invite)
                store.voice.agree()   // the voice print is part of the consent just given
                store.onboarding.append(.pair)
            } catch { self.error = error.localizedDescription }
            busy = false
        }
    }
}

enum WhaLinks {
    static let privacy = "https://\(ServerConfig.accountHost)/privacy.html"
    static let terms = "https://\(ServerConfig.accountHost)/terms.html"
}

/// Asked before an account is created or opened on this phone: what is recorded, where it goes, who else processes it.
struct ConsentSheet: View {
    @Environment(\.dismiss) private var dismiss
    let agree: () -> Void

    private let points = [
        ("Other people", "Your band records the sound around you, including other people. Record only where the law allows it, and tell the people around you."),
        ("Your journal", "Audio, transcripts and summaries are stored on the wha. server. Whoever runs that server can read them: they are not end-to-end encrypted."),
        ("Your voice (biometric data)", "Voice recognition is on by default. Your server computes a voice print from a one-minute reading, only to tell your sentences from other people's, and refines it over time. Other voices are compared, not kept. To delete it, delete your account or write to \(ServerConfig.supportEmail)."),
        ("AI services", "Audio and text are sent to Groq to be transcribed and summarised. Your questions and parts of your journal are sent to Anthropic (Claude) to write answers and to-dos."),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    WhaTitle(text: "Before you continue", size: 28)
                    ForEach(points, id: \.0) { point in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(point.0).font(Wha.font(16, 600))
                            Text(point.1).font(Wha.font(15)).lineSpacing(3).foregroundStyle(Wha.body)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Text("[Privacy policy](\(WhaLinks.privacy))").font(Wha.font(15)).tint(Wha.accent)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Button("I agree") { dismiss(); agree() }.buttonStyle(WhaPrimaryStyle()).accessibilityIdentifier("agree")
            WhaQuietButton(title: "Not now") { dismiss() }.frame(maxWidth: .infinity)
        }
        .padding(22).foregroundStyle(Wha.text)
        .presentationDetents([.large]).presentationBackground(Wha.card)
    }
}

/// Welcome back
struct SignInView: View {
    @EnvironmentObject private var store: WhaStore
    @EnvironmentObject private var bracelet: BraceletManager
    @State private var email = ""
    @State private var password = ""
    @State private var busy = false
    @State private var error: String?
    @State private var forgot = false
    @State private var writing = false
    @State private var consent = false

    var body: some View {
        WhaPage(back: "Back", onBack: { back(store) }) {
            if WhaSimple.enabled {
                SimpleTitle("Sign in", "Welcome back.")
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    WhaTitle(text: "Welcome back", size: 32)
                    Text("Sign in to find your day.").font(Wha.font(16)).foregroundStyle(Wha.muted)
                }
            }
            WhaField(label: "Email", text: $email, id: "email").keyboardType(.emailAddress).textContentType(.username)
            WhaField(label: "Password", text: $password, secure: true, id: "password").textContentType(store.isSample ? nil : .password)
            Button { forgot = true } label: { Text("Forgot password?").font(Wha.font(15)).foregroundStyle(Wha.accent).frame(minHeight: 44) }
            if let error { Text(error).font(Wha.font(14)).foregroundStyle(Wha.flame).accessibilityIdentifier("error") }
        } footer: {
            Button { consent = true } label: { if busy { ProgressView().tint(Wha.onAccent) } else { Text("Sign in").bigButton() } }
                .buttonStyle(WhaPrimaryStyle()).disabled(busy || email.isEmpty || password.isEmpty)
        }
        .sheet(isPresented: $consent) { ConsentSheet(agree: submit) }
        .alert("Your password protects your data", isPresented: $forgot) {
            Button("Write to us") { writing = true }
            Button("Close", role: .cancel) {}
        } message: {
            Text("Your password never leaves your device, so we cannot reset it. Write to us and we will help.")
        }
        // With no open account, the typed address goes with the message.
        .sheet(isPresented: $writing) { ContactSheet(replyTo: email) }
    }

    private func submit() {
        busy = true; error = nil
        Task {
            do {
                try await store.signIn(email: email, password: password)
                store.voice.agree()
                if bracelet.knownDevice == nil && !store.isSample { store.onboarding.append(.pair) } else { store.finishOnboarding() }
            } catch { self.error = error.localizedDescription }
            busy = false
        }
    }
}

/// Pair your band
struct PairView: View {
    @EnvironmentObject private var store: WhaStore
    @EnvironmentObject private var bracelet: BraceletManager
    let standalone: Bool
    let done: () -> Void
    @State private var name = ""
    @State private var pairing = false

    private var found: DiscoveredBracelet? { bracelet.discovered.first }
    private var connected: Bool { bracelet.link == .ready }
    private var canPair: Bool { store.isSample || connected || found != nil }

    private var status: String {
        if store.isSample || connected { return "Band found" }
        if case .bluetoothUnavailable = bracelet.link { return "Turn Bluetooth on" }
        if case .incompatible = bracelet.link { return "This band needs an update" }
        if pairing { return "Pairing…" }
        return found == nil ? "Searching…" : "Band found"
    }

    var body: some View {
        WhaPage(background: WhaSimple.enabled ? Wha.background : Wha.black, back: "Back", step: standalone || WhaSimple.enabled ? nil : "2 of 3",
                onBack: { if standalone { store.path.removeLast() } else { back(store) } }) {
            if WhaSimple.enabled {
                SimpleTitle("Pair your band", "Keep it close to your phone.")
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    WhaTitle(text: "Pair your band", size: 32)
                    Text("Keep it close to your phone.").font(Wha.font(16)).foregroundStyle(Wha.muted)
                }
            }
            BandImage(width: 190, height: 266).frame(maxWidth: .infinity).padding(.top, 20)
            HStack(spacing: 6) {
                Text("●").foregroundStyle(canPair ? Wha.accent : Wha.muted)
                Text(status).foregroundStyle(Wha.muted).accessibilityIdentifier("pairStatus")
            }
            .font(Wha.font(15)).frame(maxWidth: .infinity)
            if !WhaSimple.enabled { WhaField(label: "Name your band", text: $name, placeholder: "Night", id: "bandName") }
            if let message = bracelet.message {
                Text(message).font(Wha.font(14)).foregroundStyle(Wha.flame)
            } else if !canPair {
                Text("Not found? Unplug and replug the charger 5 times within 30 s. This erases its old pairing.")
                    .font(Wha.font(14)).foregroundStyle(Wha.muted)
            }
        } footer: {
            Button(action: pair) { Text("Pair").bigButton() }.buttonStyle(WhaPrimaryStyle()).disabled(!canPair || pairing)
            if !connected && !store.isSample && !standalone {
                // Signing in to an existing account: the day is already there, no band needed to read it.
                if store.onboarding.contains(.signIn) {
                    WhaQuietButton(title: "I don’t have my band with me") { store.finishOnboarding() }
                } else {
                    WhaQuietButton(title: "Do it later", action: done)
                }
            }
        }
        .onAppear {
            name = store.bandName
            if !store.isSample && !connected { bracelet.scan() }
        }
        .onDisappear { if !store.isSample { bracelet.stopScan() } }
        .onChange(of: bracelet.link) { _, link in
            if link == .idle && !pairing && !store.isSample { bracelet.scan() }
            if link == .ready && pairing { finish() }
        }
    }

    private func pair() {
        store.bandName = name.trimmingCharacters(in: .whitespaces)
        if store.isSample || connected { return finish() }
        guard let found else { return }
        pairing = true
        bracelet.select(found)
    }

    /// The paired band listens right away: there is no start button.
    private func finish() {
        pairing = false
        if !store.isSample {
            WhaNotifications.requestAuthorization()
            bracelet.listen()
        }
        done()
    }
}

/// The gestures.
struct TapView: View {
    @EnvironmentObject private var store: WhaStore
    let taps: Int
    let next: () -> Void
    @State private var pulse = false

    var body: some View {
        WhaPage(background: Wha.black, back: "Back", onBack: { back(store) }) {
            Text(taps == 2 ? "Tap twice to send tasks from what was said to your AI" : "Tap three times to stop recording for 30 minutes")
                .font(Wha.font(32, 500, relativeTo: .title1)).tracking(-1).multilineTextAlignment(.center)
                .frame(maxWidth: .infinity).fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
            ZStack {
                BandImage(width: 250, height: 350)
                HStack(spacing: 6) {
                    ForEach((0..<taps).reversed(), id: \.self) { i in
                        Arc().stroke(Wha.accent.opacity(1 - Double(i) * 0.25), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                            .frame(width: 14, height: CGFloat(40 + i * 24))
                    }
                }
                .offset(x: -92 - CGFloat(taps) * 6)
                .opacity(pulse ? 0.45 : 1)
                .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } footer: {
            Button("Next", action: next).buttonStyle(WhaPrimaryStyle())
        }
        .onAppear { if !store.isSample { withAnimation(.easeInOut(duration: 0.9).repeatForever()) { pulse = true } } }
    }

    private struct Arc: Shape {
        func path(in r: CGRect) -> Path {
            var p = Path()
            p.move(to: CGPoint(x: r.maxX, y: r.minY))
            p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.maxY), control: CGPoint(x: r.minX - r.width, y: r.midY))
            return p
        }
    }
}

/// Sending the install link through the wha. service, and what is said when it fails.
@MainActor
final class LinkSender: ObservableObject {
    @Published private(set) var busy = false
    @Published private(set) var error: String?

    func send(_ store: WhaStore, then done: @escaping () -> Void) {
        guard !busy else { return }
        busy = true; error = nil
        Task {
            do { try await store.emailDownloadLink(); done() }
            catch AccountError.offline { error = "Not sent: no connection." }
            catch AccountError.tooMany { error = "Already sent a few times. Check your spam folder, or try again in an hour." }
            catch AccountError.wrongCredentials { error = "Sign in to receive the link, or open \(ServerConfig.accountHost)/download.html on your computer." }
            catch { self.error = "Not sent. Open \(ServerConfig.accountHost)/download.html on your computer." }
            busy = false
        }
    }
}

/// Last step
struct ComputerView: View {
    @EnvironmentObject private var store: WhaStore
    @StateObject private var link = LinkSender()

    var body: some View {
        WhaPage(back: "Back", onBack: { back(store) }) {
            Image(systemName: "laptopcomputer").symbolRenderingMode(.monochrome).font(.system(size: 38, weight: .light)).foregroundStyle(Wha.accent)
                .padding(.top, 40).accessibilityHidden(true)
            WhaTitle(text: "Optional: install wha. on your computer", size: 32)
            Text("wha. also runs on your Mac or Windows PC. Your band and your iPhone work without it.")
                .font(Wha.font(17)).lineSpacing(4).foregroundStyle(Wha.body)
            Text("We can email you the link.")
                .font(Wha.font(16)).lineSpacing(4).foregroundStyle(Wha.muted)
            if let error = link.error { Text(error).font(Wha.font(14)).foregroundStyle(Wha.flame).accessibilityIdentifier("error") }
        } footer: {
            Button { link.send(store) { store.onboarding.append(.sent) } } label: {
                if link.busy { ProgressView().tint(Wha.onAccent) } else { Text("Email me the link") }
            }
            .buttonStyle(WhaPrimaryStyle()).disabled(link.busy)
            WhaQuietButton(title: "Do it later") { store.finishOnboarding() }
        }
    }
}

/// Check your email
struct SentView: View {
    @EnvironmentObject private var store: WhaStore
    @StateObject private var link = LinkSender()

    var body: some View {
        WhaPage {
            Image(systemName: "checkmark").font(.system(size: 22, weight: .bold)).foregroundStyle(Wha.onAccent)
                .frame(width: 56, height: 56).background(Wha.accent, in: Circle()).padding(.top, 116).accessibilityHidden(true)
            WhaTitle(text: "Check your email", size: 32)
            Text("We sent the link to \(store.email.isEmpty ? "your address" : store.email). Open it on your Mac or Windows PC.")
                .font(Wha.font(17)).lineSpacing(4).foregroundStyle(Wha.body)
            Text("Nothing yet? Look in your spam folder.").font(Wha.font(16)).foregroundStyle(Wha.muted).padding(.top, 12)
            if let error = link.error { Text(error).font(Wha.font(14)).foregroundStyle(Wha.flame) }
        } footer: {
            Button("Continue") { store.finishOnboarding() }.buttonStyle(WhaPrimaryStyle())
            WhaQuietButton(title: link.busy ? "Sending…" : "Send it again") { link.send(store) { store.show("Sent again") } }
        }
    }
}

/// Simple version: the same large centred title as the Voice and Agent screens.
struct SimpleTitle: View {
    let title: String
    let subtitle: String
    init(_ title: String, _ subtitle: String) { self.title = title; self.subtitle = subtitle }

    var body: some View {
        VStack(spacing: 14) {
            Text(title).font(Wha.font(44, 700, relativeTo: .largeTitle)).accessibilityAddTraits(.isHeader)
            Text(subtitle).font(Wha.font(24, 600, relativeTo: .title2))
        }
        .multilineTextAlignment(.center).frame(maxWidth: .infinity).padding(.vertical, 8)
    }
}

extension Text {
    @ViewBuilder func bigButton() -> some View {
        if WhaSimple.enabled { font(Wha.font(24, 700)).padding(.vertical, 10) } else { self }
    }
}
