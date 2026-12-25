import BraceletCore
import SwiftUI
import UIKit

/// The help conversation with Wha, about wha (in Account).
@MainActor
final class HelpChat: ObservableObject {
    struct Line: Identifiable { let id = UUID(); let mine: Bool; let text: String }

    @Published var lines: [Line] = []
    @Published var text = ""
    @Published var busy = false
    static let end = "helpEnd"

    var canSend: Bool { !busy && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    func send(store: WhaStore) {
        let question = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canSend else { return }
        // The last exchanges, so that "and then?" is understood.
        var turns: [AskThread.Turn] = []
        for (a, b) in zip(lines, lines.dropFirst()) where a.mine && !b.mine {
            turns.append(AskThread.Turn(question: a.text, answer: b.text))
        }
        text = ""
        lines.append(Line(mine: true, text: question))
        busy = true
        Task {
            var answer = "I can’t answer right now. Try again in a moment, or write to \(ServerConfig.supportEmail)."
            if let remote = store.source as? RemoteConversationSource {
                if let reply = try? await remote.help(question, history: turns) { answer = reply }
            } else if store.isSample {
                answer = "Charge the band, wear it on your wrist and keep your phone close. It listens by itself."
            }
            lines.append(Line(mine: false, text: answer))
            busy = false
        }
    }
}

struct HelpMessages: View {
    @ObservedObject var chat: HelpChat

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            bubble(HelpChat.Line(mine: false, text: "Hi, I’m Wha. Ask me anything."))
            ForEach(chat.lines) { bubble($0) }
            if chat.busy { ProgressView().tint(Wha.accent).padding(.leading, 6) }
            Color.clear.frame(height: 1).id(HelpChat.end)
        }
    }

    private func bubble(_ line: HelpChat.Line) -> some View {
        Text(SafeAnswer.attributed(line.text)).font(Wha.font(17)).lineSpacing(4).textSelection(.enabled)
            .foregroundStyle(line.mine ? Wha.onAccent : Wha.text)
            .padding(14)
            .background(line.mine ? Wha.accent : Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 18))
            .frame(maxWidth: .infinity, alignment: line.mine ? .trailing : .leading)
    }
}

struct HelpInput: View {
    @ObservedObject var chat: HelpChat
    @EnvironmentObject private var store: WhaStore

    var body: some View {
        HStack(spacing: 10) {
            TextField("", text: $chat.text, prompt: Text("Ask Wha").foregroundColor(Wha.muted), axis: .vertical)
                .font(Wha.font(17)).tint(Wha.accent).lineLimit(1...4)
                .padding(.horizontal, 18).padding(.vertical, 14).whaCard(radius: 26)
                .accessibilityIdentifier("helpField")
            Button {
                // The keyboard is put away so that the answer is visible.
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                chat.send(store: store)
            } label: {
                Image(systemName: "arrow.up").font(.system(size: 20, weight: .bold)).foregroundStyle(Wha.onAccent)
                    .frame(width: 52, height: 52).background(Wha.accent, in: Circle())
            }
            .disabled(!chat.canSend)
            .accessibilityLabel("Send").accessibilityIdentifier("helpSend")
        }
    }
}
