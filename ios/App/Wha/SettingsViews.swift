import BraceletCore
import SwiftUI

@MainActor private func pop(_ store: WhaStore) { if !store.path.isEmpty { store.path.removeLast() } }

/// Privacy. Erasing the whole journal goes through "Delete my account"; one day at a time, through Recordings.
struct PrivacyView: View {
    @EnvironmentObject private var store: WhaStore
    @Environment(\.openURL) private var openURL
    @State private var diagnostics = TelemetryReporter.enabled

    var body: some View {
        ZStack {
            WhaPage(back: store.bandTitle, onBack: { pop(store) }) {
                WhaTitle(text: "Privacy", size: 36)
                Toggle(isOn: $store.searchWeb) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Search the web").font(Wha.font(16))
                        Text("Some words from your question leave the app").font(Wha.font(13)).foregroundStyle(Wha.muted)
                    }
                }
                .tint(Wha.accent).padding(.horizontal, 20).frame(minHeight: 72).whaCard()
                .accessibilityIdentifier("searchWeb")
                Toggle(isOn: $diagnostics) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Share band diagnostics").font(Wha.font(16))
                        Text("Battery, connection and recording status. No audio, no text").font(Wha.font(13)).foregroundStyle(Wha.muted)
                    }
                }
                .tint(Wha.accent).padding(.horizontal, 20).frame(minHeight: 72).whaCard()
                .accessibilityIdentifier("diagnostics")
                .onChange(of: diagnostics) { _, on in UserDefaults.standard.set(on, forKey: TelemetryReporter.consentKey) }
                Text("Audio, transcripts and summaries are stored on the wha. server, where its operator can read them. Groq transcribes and summarises them; Anthropic’s Claude answers your questions.")
                    .font(Wha.font(13)).lineSpacing(3).foregroundStyle(Wha.muted)
                WhaLine(title: "Privacy policy") { if let url = URL(string: WhaLinks.privacy) { openURL(url) } }
                    .whaCard().accessibilityIdentifier("privacyPolicy")
            } footer: {}
        }
        .whaScreen()
    }
}

/// Account, and the "Delete my account" confirmation.
struct AccountView: View {
    @EnvironmentObject private var store: WhaStore
    @EnvironmentObject private var bracelet: BraceletManager
    @State private var confirm = false
    @State private var busy = false
    @State private var error: String?
    @State private var renaming = false
    @State private var draft = ""
    @StateObject private var help = HelpChat()

    var body: some View {
        ZStack {
            WhaPage(back: WhaSimple.enabled ? "Back" : store.bandTitle, onBack: { pop(store) }) {
                WhaTitle(text: "Account", size: 36)
                if store.email.isEmpty {
                    Text("You are using this phone without an account.").font(Wha.font(16)).foregroundStyle(Wha.muted)
                    Button("Sign in or create one") { Task { await store.signOut() } }.buttonStyle(WhaOutlineStyle())
                } else {
                    Button { draft = store.displayName; renaming = true } label: {
                        HStack(spacing: 14) {
                            Text(store.displayName.first(where: \.isLetter).map { $0.uppercased() } ?? "·").font(Wha.font(22, 600))
                                .frame(width: 56, height: 56).background(Wha.card, in: Circle())
                            VStack(alignment: .leading, spacing: 2) {
                                Text(store.displayName).font(Wha.font(18))
                                Text(store.email).font(Wha.font(14)).foregroundStyle(Wha.muted)
                            }
                        }
                    }
                    .buttonStyle(.plain).accessibilityHint("Change your name")
                    Button("Sign out") { Task { await store.signOut() } }.buttonStyle(WhaOutlineStyle()).accessibilityIdentifier("signOut")
                }
                if WhaSimple.enabled {
                    HStack {
                        Link("Privacy", destination: URL(string: WhaLinks.privacy)!)
                        Text("·")
                        Link("Terms", destination: URL(string: WhaLinks.terms)!)
                        if !store.email.isEmpty {
                            Text("·")
                            Button("Delete my account") { error = nil; confirm = true }.buttonStyle(.plain)
                        }
                    }
                    .font(Wha.font(13)).tint(Wha.muted).foregroundStyle(Wha.muted).frame(maxWidth: .infinity)
                    WhaDivider(inset: 0)
                    Text("Help").font(Wha.font(24, 700))
                    ScrollViewReader { proxy in
                        HelpMessages(chat: help)
                            .onChange(of: help.lines.count) { _, _ in
                                // After the keyboard has left.
                                Task { try? await Task.sleep(for: .seconds(0.35)); withAnimation { proxy.scrollTo(HelpChat.end, anchor: .bottom) } }
                            }
                    }
                }
            } footer: {
                if WhaSimple.enabled { HelpInput(chat: help) }
                else if !store.email.isEmpty { WhaQuietButton(title: "Delete my account") { error = nil; confirm = true } }
            }
            .accessibilityHidden(confirm)
            if confirm {
                WhaConfirm(title: "Delete my account?",
                           // The server operator's journal predates accounts and is not erased with the account.
                           message: store.developer
                               ? "Your account and what it stores are erased, and your band is unpaired. Recordings are removed in Privacy. This cannot be undone."
                               : "Your account, your journal and your recordings on the wha. server are erased, and your band is unpaired. This cannot be undone.",
                           keep: "Keep my account", destroy: "Delete my account", busy: busy, error: error,
                           onKeep: { confirm = false }) {
                    busy = true
                    Task {
                        do {
                            try await store.deleteAccount()
                            if !store.isSample { bracelet.forgetDevice() }
                        } catch { self.error = error.localizedDescription }
                        busy = false
                    }
                }
            }
        }
        .whaScreen()
        .alert("Your name", isPresented: $renaming) {
            TextField("Name", text: $draft)
            Button("Save") { store.name = draft.trimmingCharacters(in: .whitespaces) }
            Button("Cancel", role: .cancel) {}
        }
    }
}

/// The subscription: price, lifetime benefit, cancellation. No purchase or payment link in the app (Apple's rules).
struct SubscriptionView: View {
    @EnvironmentObject private var store: WhaStore
    @State private var membership: Membership?
    @State private var loaded = false
    @State private var confirm = false
    @State private var busy = false
    @State private var error: String?

    private var running: Membership? { membership?.isRunning == true ? membership : nil }

    var body: some View {
        ZStack {
            WhaPage(back: store.bandTitle, onBack: { pop(store) }) {
                WhaTitle(text: "Subscription", size: 36)
                if let membership {
                    plan(membership)
                } else if loaded {
                    Text("No subscription on this account.").font(Wha.font(16)).foregroundStyle(Wha.muted)
                        .accessibilityIdentifier("noSubscription")
                } else if error == nil {
                    ProgressView().tint(Wha.accent).frame(maxWidth: .infinity)
                }
                if let error, !confirm {
                    Text(error).font(Wha.font(14)).foregroundStyle(Wha.flame).accessibilityIdentifier("subscriptionError")
                }
            } footer: {
                if !loaded && error != nil {
                    Button("Try again") { Task { await load() } }.buttonStyle(WhaOutlineStyle())
                } else if let running, running.canceling {
                    Button { change(canceled: false) } label: {
                        if busy { ProgressView().tint(Wha.onAccent) } else { Text("Keep my subscription") }
                    }
                    .buttonStyle(WhaPrimaryStyle()).disabled(busy).accessibilityIdentifier("resumeSubscription")
                } else if running != nil {
                    WhaQuietButton(title: "Cancel subscription") { error = nil; confirm = true }
                }
            }
            .accessibilityHidden(confirm)
            if confirm, let running {
                WhaConfirm(title: "Cancel your subscription?",
                           message: "It stays active until \(day(running.periodEnd)), then nothing more is charged."
                               + (running.lifetime ? " Once it ends, your lifetime 50% off is lost." : ""),
                           keep: "Keep my subscription", destroy: "Cancel subscription", busy: busy, error: error,
                           onKeep: { confirm = false }) { change(canceled: true) }
            }
        }
        .whaScreen()
        .task { await load() }
    }

    private func plan(_ m: Membership) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 12) {
                if m.lifetime && m.isRunning {
                    Text("Lifetime advantage · 50% off").font(Wha.font(13, 600)).foregroundStyle(Wha.onAccent)
                        .padding(.horizontal, 12).padding(.vertical, 5).background(Wha.accent, in: Capsule())
                        .accessibilityIdentifier("lifetimeBadge")
                }
                Text("wha. membership").font(Wha.font(16, 600))
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if m.price < m.full {
                        Text(Membership.euros(m.full)).strikethrough().font(Wha.font(18)).foregroundStyle(Wha.muted)
                            .accessibilityLabel("Normally \(Membership.euros(m.full))")
                    }
                    Text(Membership.euros(m.price)).font(Wha.font(34, 600))
                    Text("/ month").font(Wha.font(14)).foregroundStyle(Wha.muted)
                }
                Text(status(m)).font(Wha.font(15)).foregroundStyle(Wha.body).accessibilityIdentifier("subscriptionStatus")
            }
            .padding(20).frame(maxWidth: .infinity, alignment: .leading).whaCard()
            if m.lifetime && m.isRunning {
                Text("You keep \(Membership.euros(m.price)) instead of \(Membership.euros(m.full)) for as long as your subscription runs.")
                    .font(Wha.font(14)).foregroundStyle(Wha.muted)
            }
            if let since = m.since {
                Text("Member since \(day(since))").font(Wha.font(13)).foregroundStyle(Wha.muted)
            }
        }
    }

    private func status(_ m: Membership) -> String {
        if !m.isRunning { return "Your subscription has ended." }
        if m.canceling { return "Canceled. Active until \(day(m.periodEnd)), then nothing more is charged." }
        if m.status == "trialing" { return "Free until \(day(m.trialEnd)). First payment that day." }
        if m.status == "active" { return "Next payment on \(day(m.periodEnd))." }
        return "The last payment did not go through. Write to \(ServerConfig.supportEmail)."
    }

    private func day(_ date: Date?) -> String {
        guard let date else { return "the end of the period" }
        return date.formatted(.dateTime.day().month(.wide).year().locale(Locale(identifier: "en_GB")))
    }

    private func load() async {
        error = nil
        do {
            membership = try await store.membership()
            loaded = true
        } catch {
            if !Task.isCancelled { self.error = "Couldn’t load your subscription. Check your connection." }
        }
    }

    private func change(canceled: Bool) {
        busy = true; error = nil
        Task {
            do {
                membership = try await store.setMembership(canceled: canceled)
                confirm = false
            } catch { self.error = canceled ? "Not canceled. Try again." : "Not changed. Try again." }
            busy = false
        }
    }
}

/// A list of rows in a card.
struct WhaLine: View {
    let title: String
    var caption: String?
    var value: String?
    var action: (() -> Void)?

    var body: some View {
        let content = HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(Wha.font(16, caption == nil ? 400 : 600))
                if let caption { Text(caption).font(Wha.font(13)).foregroundStyle(Wha.muted) }
            }
            Spacer(minLength: 4)
            if let value { Text(value).font(Wha.font(16)).foregroundStyle(Wha.muted) }
            else if action != nil { Text("›").foregroundStyle(caption == nil ? Wha.muted : Wha.accent) }
        }
        .padding(.horizontal, 20).frame(minHeight: caption == nil ? 58 : 72).contentShape(Rectangle())
        if let action { Button(action: action) { content }.buttonStyle(.plain) }
        else { content.accessibilityElement(children: .combine) }
    }
}

/// Help, and Contact.
struct HelpView: View {
    @EnvironmentObject private var store: WhaStore
    @State private var contact = false

    var body: some View {
        WhaPage(back: store.bandTitle, onBack: { pop(store) }) {
            WhaTitle(text: "Help", size: 36)
            VStack(spacing: 0) {
                WhaLine(title: "Connect your agent", caption: "Needed so your agent can read your day") { store.path.append(.agent) }
                WhaDivider(inset: 20)
                if !WhaSimple.enabled {
                    VoiceLine(voice: store.voice) { store.path.append(.voice) }
                    WhaDivider(inset: 20)
                }
                if !WhaSimple.enabled {
                    WhaLine(title: "About you") { store.path.append(.about) }
                        .accessibilityIdentifier("menuAbout")
                    WhaDivider(inset: 20)
                }
                WhaLine(title: "My band is not listening") { store.path.append(.notListening) }
                WhaDivider(inset: 20)
                WhaLine(title: "Pair the band again") { store.path.append(.pairAgain) }
            }
            .padding(.vertical, 4).whaCard()
            Spacer(minLength: 0)
            VersionLine()
        } footer: {
            Button("Contact us") { contact = true }.buttonStyle(WhaPrimaryStyle()).accessibilityIdentifier("contact")
        }
        .sheet(isPresented: $contact) { ContactSheet() }
        .task { await store.refreshDeveloper() }
    }
}

/// The "a few lines about you" card, used to suggest better tasks.
struct AboutView: View {
    @EnvironmentObject private var store: WhaStore
    @State private var text = ""
    @State private var loaded = false
    @State private var busy = false
    @State private var error: String?
    @FocusState private var focused: Bool

    var body: some View {
        WhaPage(back: "Help", onBack: { pop(store) }) {
            WhaTitle(text: "About you", size: 36)
            Text("A few lines help wha. suggest better tasks.").font(Wha.font(16)).foregroundStyle(Wha.muted)
            TextField("", text: $text,
                      prompt: Text("Your work, your current projects, and what your agent can do for you.").foregroundColor(Wha.muted),
                      axis: .vertical)
                .font(Wha.font(16)).tint(Wha.accent).lineLimit(6...14).padding(16).focused($focused)
                .disabled(!loaded || busy)
                .background(Wha.card, in: RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Wha.line))
                .onChange(of: text) { _, value in
                    if value.unicodeScalars.count > TaskProfile.limit { text = TaskProfile.clipped(value) }
                }
                .accessibilityLabel("About you").accessibilityIdentifier("aboutText")
            HStack {
                Text("Stored with your journal and used to write your tasks.")
                Spacer(minLength: 8)
                Text("\(text.unicodeScalars.count)/\(TaskProfile.limit)").monospacedDigit().accessibilityIdentifier("aboutCount")
            }
            .font(Wha.font(13)).foregroundStyle(Wha.muted)
            if let error {
                Text(error).font(Wha.font(14)).foregroundStyle(Wha.flame).accessibilityIdentifier("aboutError")
            }
        } footer: {
            // Without having read the card, nothing is saved: an empty field would overwrite it.
            if !loaded && error != nil {
                Button("Try again") { Task { await load() } }.buttonStyle(WhaOutlineStyle())
            }
            Button(action: save) { if busy { ProgressView().tint(Wha.onAccent) } else { Text("Save") } }
                .buttonStyle(WhaPrimaryStyle()).disabled(!loaded || busy).accessibilityIdentifier("aboutSave")
        }
        .task { await load() }
    }

    private func load() async {
        guard !loaded else { return }
        error = nil
        do {
            text = TaskProfile.clipped(try await store.source.profile())
            loaded = true
        } catch {
            if !Task.isCancelled { self.error = "Couldn’t load your text. Check your connection." }
        }
    }

    private func save() {
        busy = true; error = nil; focused = false
        Task {
            do {
                try await store.source.saveProfile(text.trimmingCharacters(in: .whitespacesAndNewlines))
                store.show("Saved")
                if store.path.last == .about { pop(store) }
            } catch { self.error = "Not saved. Try again." }
            busy = false
        }
    }
}

private struct VoiceLine: View {
    @ObservedObject var voice: VoiceAccount
    let open: () -> Void

    var body: some View {
        WhaLine(title: "Your voice", value: voice.summary.line + "  ›", action: open)
            .accessibilityIdentifier("menuVoice")
            .onAppear { voice.reload() }
    }
}

/// The version, not looking like a button. Three quick taps open the settings, for the developer account only.
struct VersionLine: View {
    @EnvironmentObject private var store: WhaStore
    @State private var taps = 0
    @State private var last = Date.distantPast

    var body: some View {
        Text("wha. \(WhaStore.appVersion)").font(Wha.font(13)).foregroundStyle(Wha.muted.opacity(0.7))
            .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
            .onTapGesture {
                let now = Date()
                taps = now.timeIntervalSince(last) < 1 ? taps + 1 : 1
                last = now
                guard taps >= 3 else { return }
                taps = 0
                if store.developer { store.path.append(.advanced) }
            }
            .accessibilityIdentifier("version")
    }
}

struct ContactSheet: View {
    /// Reply address when nobody is signed in (forgotten password).
    var replyTo = ""
    @EnvironmentObject private var store: WhaStore
    @Environment(\.dismiss) private var dismiss
    @State private var message = ""
    @State private var sending = false
    @State private var error: String?
    @FocusState private var focused: Bool

    private var clean: String { message.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(spacing: 18) {
            HStack {
                Button { dismiss() } label: { Text("Cancel").foregroundStyle(Wha.muted).frame(minHeight: 44) }
                    .disabled(sending)
                Spacer()
                Text("Contact us").font(Wha.font(17, 600))
                Spacer()
                Button(action: send) {
                    Group {
                        if sending { ProgressView().tint(Wha.accent) } else { Text("Send").font(Wha.font(17, 600)).foregroundStyle(Wha.accent) }
                    }
                    .frame(minWidth: 44, minHeight: 44)
                }
                .disabled(sending || clean.isEmpty || clean.unicodeScalars.count > AccountClient.maximumMessage)
                .accessibilityIdentifier("contactSend")
            }
            .font(Wha.font(17))
            TextField("", text: $message, prompt: Text("What can we help with?").foregroundColor(Wha.muted), axis: .vertical)
                .font(Wha.font(17)).lineLimit(5...12).padding(16).focused($focused).disabled(sending)
                .background(Wha.tile, in: RoundedRectangle(cornerRadius: 16))
                .accessibilityIdentifier("contactMessage")
            if clean.unicodeScalars.count > AccountClient.maximumMessage {
                Text("Too long: \(AccountClient.maximumMessage) characters at most.").font(Wha.font(14)).foregroundStyle(Wha.flame)
            } else if let error {
                Text(error).font(Wha.font(14)).foregroundStyle(Wha.flame).accessibilityIdentifier("contactError")
            }
            Spacer()
        }
        .padding(20).foregroundStyle(Wha.text)
        .presentationDetents([.medium]).presentationDragIndicator(.visible).presentationBackground(Wha.card)
        .interactiveDismissDisabled(sending)
        .onAppear { focused = true }
    }

    private func send() {
        sending = true; error = nil
        Task {
            do {
                try await store.sendContact(clean, replyTo: replyTo)
                dismiss()
            } catch AccountError.offline { error = "Not sent: no connection. Your message is still here." }
            catch AccountError.tooMany { error = "Not sent: too many messages. Try again later." }
            catch { self.error = "Not sent. Try again in a moment." }
            sending = false
        }
    }
}

/// Three checks, with the real values.
struct NotListeningView: View {
    @EnvironmentObject private var store: WhaStore
    @State private var contact = false

    var body: some View {
        WhaPage(back: "Help", onBack: { pop(store) }) {
            WhaTitle(text: "Not listening?", size: 36)
            Text("Check these three things.").font(Wha.font(16)).foregroundStyle(Wha.muted)
            WithBandFace { face, _ in
                VStack(spacing: 0) {
                    WhaLine(title: "Battery", value: face.percent.map { "\($0)%" } ?? (face.input.charging ? "Charging" : "Unknown"))
                    WhaDivider(inset: 20)
                    WhaLine(title: "Bluetooth is on", value: face.bluetoothOn ? "Yes" : "No")
                    WhaDivider(inset: 20)
                    WhaLine(title: "Not paused", value: face.condition.isPaused ? "No" : "Yes")
                }
                .padding(.vertical, 4).whaCard()
            }
        } footer: {
            Button("Pair the band again") { store.path.append(.pairAgain) }.buttonStyle(WhaPrimaryStyle())
            Button("Contact us") { contact = true }.buttonStyle(WhaOutlineStyle())
        }
        .sheet(isPresented: $contact) { ContactSheet() }
    }
}

/// Makes the band discoverable again using its charger.
struct PairAgainView: View {
    @EnvironmentObject private var store: WhaStore
    @EnvironmentObject private var bracelet: BraceletManager
    @State private var contact = false
    private let steps = ["Plug the band into power", "Unplug it", "Do this 5 times in a row"]

    var body: some View {
        WhaPage(back: "Not listening?", onBack: { pop(store) }) {
            WhaTitle(text: "Erase the pairing", size: 36)
            Text("Only if you change phones or your phone cannot find the band. The band forgets its iPhone, loses the sound not yet sent, and stops recording until you pair it again.").font(Wha.font(16)).lineSpacing(4).foregroundStyle(Wha.muted)
            VStack(spacing: 0) {
                ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                    if index > 0 { WhaDivider(inset: 20) }
                    HStack(spacing: 14) {
                        Text("\(index + 1)").font(Wha.font(15, 600)).foregroundStyle(Wha.accent).frame(width: 32, height: 32).background(Wha.tile, in: Circle())
                        Text(step).font(Wha.font(16))
                        Spacer()
                    }
                    .padding(.horizontal, 20).frame(minHeight: 64).accessibilityElement(children: .combine)
                }
            }
            .padding(.vertical, 4).whaCard()
            Text("Do it within 30 seconds. After the fifth time, the pairing is erased. Then pair it with your phone. If your phone still lists it in Settings › Bluetooth, forget it there first.")
                .font(Wha.font(14)).lineSpacing(3).foregroundStyle(Wha.muted)
        } footer: {
            Button("Pair the band") {
                if !store.isSample { bracelet.forgetDevice() }
                store.path.append(.pairBand)
            }
            .buttonStyle(WhaPrimaryStyle())
            Button("Still stuck? Contact us") { contact = true }.buttonStyle(WhaOutlineStyle())
        }
        .sheet(isPresented: $contact) { ContactSheet() }
    }
}
