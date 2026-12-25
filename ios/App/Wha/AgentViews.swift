import BraceletCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The open account's agent key. It only lives in memory, for the duration of this page.
@MainActor
final class AgentKeyModel: ObservableObject {
    /// The copy leaves the clipboard after this delay, and does not travel to other devices.
    static let clipboardLife: TimeInterval = 10 * 60

    /// nil: not known yet.
    @Published private(set) var isSet: Bool?
    @Published private(set) var key: String?
    @Published private(set) var busy = false
    @Published private(set) var error: String?
    @Published var copied = false
    private let client = AgentAccessClient()

    func load(sample: Bool) async {
        if sample {
            if isSet == nil { isSet = Self.sampleSet }
            return
        }
        let token = JournalAuth.token(.read)
        guard !token.isEmpty else { return }
        if let value = try? await client.isSet(token: token), key == nil, !busy { isSet = value }
    }

    func create(sample: Bool) async {
        await perform(sample: sample) { token in
            if let token { self.key = try await self.client.create(token: token) }
            else { self.key = "wha_sample_key_0123456789" }
            self.isSet = true
            self.copied = false
        }
    }

    func revoke(sample: Bool) async {
        await perform(sample: sample) { token in
            if let token { try await self.client.delete(token: token) }
            self.key = nil
            self.isSet = false
            self.copied = false
        }
    }

    func copy() {
        guard let key else { return }
        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: AgentInstructions.text(key: key)]],
                                      options: [.localOnly: true,
                                                .expirationDate: Date().addingTimeInterval(Self.clipboardLife)])
        copied = true
    }

    /// - Parameter work: receives the token, or nil with sample data.
    private func perform(sample: Bool, _ work: (String?) async throws -> Void) async {
        guard !busy else { return }
        busy = true; error = nil
        do {
            if sample {
                try await Task.sleep(for: .seconds(0.3))
                #if DEBUG
                if DebugOptions.value(after: "-agentResult") == "network" { throw AgentAccessError.offline }
                #endif
                try await work(nil)
            } else {
                let token = JournalAuth.token(.read)
                guard !token.isEmpty else { throw AgentAccessError.signIn }
                try await work(token)
            }
        } catch { self.error = error.localizedDescription }
        busy = false
    }

    private static var sampleSet: Bool {
        #if DEBUG
        return DebugOptions.value(after: "-agentKey") == "set"
        #else
        return false
        #endif
    }
}

/// 0.6 · Connect wha. to your agent
struct AgentView: View {
    private enum Question { case replace, revoke }

    @EnvironmentObject private var store: WhaStore
    let standalone: Bool
    let done: () -> Void
    @StateObject private var model = AgentKeyModel()
    @State private var question: Question?
    @State private var target: Target?
    @State private var connected = false
    @State private var wearing = false
    @State private var background = false
    @State private var keywords = false
    /// An agent was already connected on opening: it is possible to leave right away.
    @State private var already = false
    @State private var since = Date()

    private var canAsk: Bool { store.isSample || !JournalAuth.token(.read).isEmpty }

    var body: some View {
        Group { if !WhaSimple.enabled { full } else if keywords { words } else if background { staysOpen } else if wearing { wear } else { simple } }
            .whaScreen()
            .task { await model.load(sample: store.isSample) }
            .onAppear {
                #if DEBUG
                if store.isSample, DebugOptions.value(after: "-wearScreen") == "yes" { wearing = true }
                if store.isSample, DebugOptions.value(after: "-wordsScreen") == "yes" { keywords = true }
                if store.isSample, DebugOptions.value(after: "-backgroundScreen") == "yes" { background = true }
                #endif
            }
            .task { if WhaSimple.enabled { await waitForAgent() } }
    }

    /// A single gesture: tap your agent. The key is copied and the agent opens.
    private enum Target: String, CaseIterable {
        case muse = "Muse", claude = "Claude", chatgpt = "ChatGPT", gemini = "Gemini"
        case grok = "Grok", perplexity = "Perplexity", mistral = "Mistral", copilot = "Copilot"
        var identifier: String { "agent-" + rawValue.lowercased() }
        var url: URL? {
            switch self {
            case .muse: URL(string: "https://muse.ai/thread/new")
            case .claude: URL(string: "https://claude.ai/new")
            // "chatgpt://" and "/chat": the only links their apps accept to open.
            case .chatgpt: URL(string: "chatgpt://")
            case .gemini: URL(string: "https://gemini.google.com/chat")
            case .grok: URL(string: "https://grok.com/")
            case .perplexity: URL(string: "https://www.perplexity.ai/search")
            case .mistral: URL(string: "https://chat.mistral.ai/chat/")
            case .copilot: URL(string: "https://copilot.microsoft.com/tasks")
            }
        }
    }

    private var simple: some View {
        ZStack {
            WhaPage(back: "Back", onBack: {
                if standalone { store.path.removeLast() } else if !store.onboarding.isEmpty { store.onboarding.removeLast() }
            }) {
                VStack(spacing: 22) {
                    Text(connected || (already && !model.copied) ? "Connected" : model.copied ? "Waiting for your agent" : "Connect your agent")
                        .font(Wha.font(44, 700, relativeTo: .largeTitle))
                    Text(connected ? "Your agent can now read your days." : model.copied ? "Paste it into \(target?.rawValue ?? "your agent") and send." : already ? "Tap an agent to connect another one." : "Pick yours, then paste.")
                        .font(Wha.font(28, 600, relativeTo: .title1))
                    if connected {
                        Image(systemName: "checkmark.circle.fill").font(.system(size: 90)).foregroundStyle(Wha.accent)
                    } else if model.copied {
                        ProgressView().controlSize(.large).tint(Wha.accent).padding(.top, 20)
                    } else {
                    LazyVGrid(columns: [GridItem(spacing: 12), GridItem(spacing: 12)], spacing: 10) {
                        ForEach(Target.allCases, id: \.self) { agent in
                            Button { pick(agent) } label: {
                                VStack(spacing: 6) {
                                    // Initial instead of a third-party logo.
                                    Text(String(agent.rawValue.prefix(1))).font(Wha.font(22, 700)).foregroundStyle(Wha.accent)
                                        .frame(width: 40, height: 40).overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Wha.line))
                                    Text(agent.rawValue).font(Wha.font(19, 600)).foregroundStyle(Wha.text)
                                        .lineLimit(1)
                                    Text("Copy & open").font(Wha.font(14, 600)).foregroundStyle(Wha.accent)
                                }
                                .frame(maxWidth: .infinity, minHeight: 118).whaCard(radius: 22)
                            }
                            .buttonStyle(.plain).disabled(model.busy || !canAsk)
                            .accessibilityIdentifier(agent.identifier)
                        }
                    }
                    Button("Other agent: copy only") { pick(nil) }
                        .font(Wha.font(18)).foregroundStyle(Wha.accent).disabled(model.busy || !canAsk)
                    }
                    if !canAsk {
                        Text("Sign in to create a key.").font(Wha.font(20)).foregroundStyle(Wha.muted)
                    }
                    if let error = model.error {
                        Text(error).font(Wha.font(20)).foregroundStyle(Wha.flame).accessibilityIdentifier("agentError")
                    }
                }
                .multilineTextAlignment(.center).frame(maxWidth: .infinity)
            } footer: {
                        // Move on only after a sign of life from the agent.
                if connected {
                    big("Continue") { if standalone { done() } else { wearing = true } }.accessibilityIdentifier("agentDone")
                } else if model.copied {
                    if target != nil { big("Open \(target!.rawValue) again") { open() } }
                    WhaQuietButton(title: "Choose another agent") { model.copied = false }
                }
            }
            .accessibilityHidden(question != nil)
            if question != nil {
                WhaConfirm(title: "Replace your key?",
                           message: "An agent connected before stops working until you paste the new key.",
                           keep: "Keep my key", destroy: "Replace key", onKeep: { question = nil }) {
                    question = nil
                    Task { await model.create(sample: store.isSample); copyAndOpen() }
                }
            }
        }
    }

    /// The last onboarding page.
    private var wear: some View {
        WhaPage {
            VStack(spacing: 24) {
                BandImage(width: 110, height: 154)
                Text("Wear your band every day").font(Wha.font(44, 700, relativeTo: .largeTitle))
                Text("One charge lasts about 3 days.")
                    .font(Wha.font(26, 600, relativeTo: .title2)).lineSpacing(6)
            }
            .multilineTextAlignment(.center).frame(maxWidth: .infinity, minHeight: 520)
        } footer: {
            big("Continue") { background = true }.accessibilityIdentifier("wearStart")
        }
    }

    /// A page of its own: an app swiped closed is no longer relaunched by iOS.
    private var staysOpen: some View {
        WhaPage {
            VStack(spacing: 24) {
                Image(systemName: "iphone").font(.system(size: 90, weight: .light)).foregroundStyle(Wha.accent)
                    .accessibilityHidden(true)
                Text("Keep wha. open in the background").font(Wha.font(40, 700, relativeTo: .largeTitle))
                Text("Never swipe it closed, or your recordings stop arriving.")
                    .font(Wha.font(26, 600, relativeTo: .title2)).lineSpacing(6)
            }
            .multilineTextAlignment(.center).frame(maxWidth: .infinity, minHeight: 520)
        } footer: {
            big("Continue") { keywords = true }.accessibilityIdentifier("backgroundContinue")
        }
    }

    /// The word to say: "Memo". Voice erasing is not announced, as it does not erase anything yet.
    private var words: some View {
        WhaPage {
            VStack(spacing: 24) {
                Text("Say “Memo”").font(Wha.font(48, 700, relativeTo: .largeTitle))
                ForEach(["“Memo, send this to Sam.”", "“Memo, remind me to call Mum.”"], id: \.self) { example in
                    Text(example).font(Wha.font(24, 600, relativeTo: .title2))
                        .frame(maxWidth: .infinity).padding(.vertical, 20).padding(.horizontal, 12).whaCard(radius: 20)
                }
                Text("Your agent gets it.").font(Wha.font(24, 600, relativeTo: .title2)).foregroundStyle(Wha.muted)
            }
            .multilineTextAlignment(.center).frame(maxWidth: .infinity, minHeight: 520)
        } footer: {
            big("Start", action: done).accessibilityIdentifier("wordsStart")
        }
    }

    private func big(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).font(Wha.font(24, 700)).padding(.vertical, 10) }.buttonStyle(WhaPrimaryStyle())
    }

    private func pick(_ agent: Target?) {
        target = agent
        // A key may already exist: replacing it cuts off the connected agent, so ask.
        if model.key != nil { copyAndOpen() }
        else if model.isSet == false { Task { await model.create(sample: store.isSample); copyAndOpen() } }
        else { question = .replace }
    }

    private func copyAndOpen() {
        guard model.key != nil else { return }
        since = Date()
        model.copy()
        open()
    }

    private func open() {
        guard !store.isSample, let target, let url = target.url else { return }
        UIApplication.shared.open(url) { opened in
            // App missing: the website.
            if !opened, target == .chatgpt, let web = URL(string: "https://chatgpt.com/") { UIApplication.shared.open(web) }
        }
    }

    /// Waits for the agent's first call with the key (after the copy).
    private func waitForAgent() async {
        if store.isSample {
            #if DEBUG
            already = DebugOptions.value(after: "-agentKey") == "set"
            #endif
        } else if let screen = try? await SimpleScreen.load() {
            already = screen.muse.last_access_ms != nil
        }
        while !Task.isCancelled, !connected {
            if store.isSample {
                #if DEBUG
                if DebugOptions.value(after: "-agentAlive") == "yes", model.copied, Date().timeIntervalSince(since) > 6 { connected = true }
                #endif
            } else if model.copied, let screen = try? await SimpleScreen.load(), let last = screen.muse.last_access_ms,
                      Double(last) / 1000 > since.timeIntervalSince1970 - 60 {
                connected = true
            }
            try? await Task.sleep(for: .seconds(3))
        }
    }

    private var full: some View {
        ZStack {
            WhaPage(back: "Back", step: standalone ? nil : "3 of 3",
                    onBack: { if standalone { store.path.removeLast() } else if !store.onboarding.isEmpty { store.onboarding.removeLast() } }) {
                VStack(alignment: .leading, spacing: 8) {
                    WhaTitle(text: "Connect wha. to your agent", size: 32)
                    Text("Create a key, copy this and paste it to Claude or your own agent.")
                        .font(Wha.font(16)).lineSpacing(3).foregroundStyle(Wha.muted)
                }
                Text(AgentInstructions.text(key: model.key.map(AgentInstructions.masked) ?? "<your key>"))
                    .font(.system(size: 13, design: .monospaced)).lineSpacing(5)
                    .padding(18).frame(maxWidth: .infinity, alignment: .leading)
                    .whaCard().overlay(RoundedRectangle(cornerRadius: 24).strokeBorder(Wha.line))
                    .accessibilityIdentifier("agentInstructions")
                if !canAsk {
                    Text("Sign in to create a key.").font(Wha.font(14)).foregroundStyle(Wha.muted)
                } else if model.key != nil {
                    Button(model.copied ? "Copied" : "Copy") { model.copy() }.buttonStyle(WhaPrimaryStyle())
                    Text("The key is shown only now and is not kept on this phone. The copy leaves the clipboard after 10 minutes.")
                        .font(Wha.font(13)).foregroundStyle(Wha.muted)
                    Button("Replace key") { question = .replace }.buttonStyle(WhaOutlineStyle()).disabled(model.busy)
                } else {
                    if model.isSet == true {
                        Text("A key already exists. It can’t be shown again.").font(Wha.font(14)).foregroundStyle(Wha.muted)
                    }
                    Button {
                        // With no reply from the server, a key may exist: ask before replacing it.
                        if model.isSet == false { Task { await model.create(sample: store.isSample) } }
                        else { question = .replace }
                    } label: {
                        if model.busy { ProgressView().tint(Wha.text) } else { Text(model.isSet == true ? "Replace key" : "Create key") }
                    }
                    .buttonStyle(WhaOutlineStyle()).disabled(model.busy)
                }
                if let error = model.error {
                    Text(error).font(Wha.font(14)).foregroundStyle(Wha.flame).accessibilityIdentifier("agentError")
                }
                if standalone && model.isSet == true && canAsk {
                    WhaQuietButton(title: "Revoke key") { question = .revoke }
                }
            } footer: {
                Button("I pasted it", action: done).buttonStyle(WhaPrimaryStyle())
                if !standalone { WhaQuietButton(title: "Do it later", action: done) }
            }
            .accessibilityHidden(question != nil)
            if let question {
                let replace = question == .replace
                WhaConfirm(title: replace ? "Replace your key?" : "Revoke your key?",
                           message: replace ? "A key you created before stops working. Your agent needs the new one."
                               : "Your agent loses access until you give it a new key.",
                           keep: "Keep my key", destroy: replace ? "Replace key" : "Revoke key",
                           onKeep: { self.question = nil }) {
                    self.question = nil
                    Task {
                        if replace { await model.create(sample: store.isSample) }
                        else { await model.revoke(sample: store.isSample) }
                    }
                }
            }
        }
    }
}
