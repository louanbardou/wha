import BraceletCore
import SwiftUI

/// The main screen.
struct TodayView: View {
    @EnvironmentObject private var store: WhaStore
    @EnvironmentObject private var bracelet: BraceletManager
    @Environment(\.scenePhase) private var scenePhase
    @State private var openDetail = false
    @State private var sending: Set<String> = []
    /// The question asked and its follow-ups: they replace the list, on the same page.
    @StateObject private var chat = ChatModel()

    static let suggestions = ["What did I promise today?", "Sum up my morning", "What should I do next?"]

    var body: some View {
        WithBandFace { face, now in
            VStack(alignment: .leading, spacing: 0) {
                header(face, now)
                if case .low(let percent, _) = face.condition { lowCard(percent) }
                if face.condition == .pairingLost { unpairedCard }
                if chat.turns.isEmpty {
                GeometryReader { geo in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            VStack(spacing: 8) {
                                ForEach(store.todos) { card($0) }
                            }
                            .task(id: store.todos.map(\.text)) { store.noteTodosShown() }
                            if store.todos.isEmpty {
                                Text("Nothing to do yet.").font(Wha.font(16)).foregroundStyle(Wha.muted)
                                    .padding(.top, 8).accessibilityIdentifier("empty")
                            }
                            Spacer(minLength: 16)
                            if showsSuggestions(face) && !store.suggestions.isEmpty { suggestions }
                        }
                        .frame(maxWidth: .infinity, minHeight: geo.size.height, alignment: .topLeading)
                    }
                    .refreshable { await store.refreshToday() }
                    .scrollDismissesKeyboard(.interactively)
                }
                .padding(.top, 18)
                } else {
                    AnswerThread(chat: chat)
                }
                AskBar(chat: chat, placeholder: placeholder, enabled: store.online, submit: ask, stop: { chat.stop(store: store) })
            }
            .padding(.horizontal, 22).padding(.top, 8).padding(.bottom, 10)
        }
        .whaScreen()
        .onAppear { if chat.turns.isEmpty, let opening = WhaSample.openingQuestion() { ask(opening) } }
        .task(id: [scenePhase == .active, store.online]) {
            guard scenePhase == .active else { return }
            var quick = 0
            while !Task.isCancelled {
                await store.refreshToday()
                // A list being prepared is read again soon, without blocking anything; not indefinitely.
                quick = store.todayUpdating ? quick + 1 : 0
                try? await Task.sleep(for: .seconds((1...30).contains(quick) ? 8 : 300))
            }
        }
    }

    private func header(_ face: BandFace, _ now: Date) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 8) {
                WhaTitle(text: title(now), size: 36)
                status(face, now)
            }
            Spacer(minLength: 4)
            Button { store.path.append(.band) } label: { ring(face) }
                .buttonStyle(.plain)
                .accessibilityLabel(store.bandTitle + (face.percent.map { ", battery \($0)%" } ?? ""))
                .accessibilityIdentifier("openBand")
                .padding(.top, -6).padding(.trailing, -6)
        }
    }

    private func title(_ now: Date) -> String {
        let day = WhaText.weekday(store.isSample ? store.source.today : now)
        return store.displayName.isEmpty ? day : "\(day),\n\(store.displayName)"
    }

    private func status(_ face: BandFace, _ now: Date) -> some View {
        // The "Battery low" card already says the rest.
        var condition = face.condition
        if case .low = condition { condition = .listening }
        let detail = condition.detail()
        return VStack(alignment: .leading, spacing: 0) {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle()
                .fill(condition.isPaused ? .clear : condition.isActive ? Wha.accent : Wha.muted)
                .overlay(Circle().strokeBorder(Wha.muted, lineWidth: condition.isPaused ? 1.5 : 0))
                .frame(width: 7, height: 7)
            if detail != nil {
                Button { openDetail.toggle() } label: {
                    HStack(spacing: 6) {
                        Text(condition.title(now: now)).multilineTextAlignment(.leading)
                        Image(systemName: "info.circle").font(.system(size: 12)).foregroundStyle(Wha.accent)
                    }
                    .frame(minHeight: 30).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityIdentifier("status")
            } else {
                Text(condition.title(now: now)).frame(minHeight: 30).accessibilityIdentifier("status")
            }
            if condition.isPaused {
                Button { BandControls.resume(bracelet, store) } label: {
                    Text("Resume now").foregroundStyle(Wha.accent).frame(minHeight: 30)
                }
                .buttonStyle(.plain).accessibilityIdentifier("resume")
            }
        }
        if openDetail, let detail {
            Text(detail).font(Wha.font(13)).foregroundStyle(Wha.accent).fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 15).accessibilityIdentifier("statusDetail")
        }
        }
        .font(Wha.font(14)).foregroundStyle(Wha.muted)
    }

    private func ring(_ face: BandFace) -> some View {
        let low = (face.percent ?? 100) <= BandCondition.lowThreshold
        return ZStack {
            Circle().trim(from: 0, to: 0.75).stroke(Wha.line, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(135))
            Circle().trim(from: 0, to: 0.75 * Double(face.percent ?? 0) / 100)
                .stroke(low ? Wha.flame : face.condition.isPaused ? Wha.muted : Wha.accent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(135))
            BandImage(width: 52, height: 72, dimmed: !face.condition.isActive)
        }
        .frame(width: 90, height: 90).contentShape(Rectangle())
    }

    private func lowCard(_ percent: Int) -> some View {
        HStack(spacing: 14) {
            Image(systemName: "battery.25percent").font(.system(size: 20)).foregroundStyle(Wha.text)
            VStack(alignment: .leading, spacing: 2) {
                Text("Battery low · \(percent)%").font(Wha.font(15, 600))
                Text("Charge tonight.")
                    .font(Wha.font(13)).foregroundStyle(Wha.muted)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16).padding(.vertical, 10).whaCard(radius: 16)
        .padding(.top, 12)
        .accessibilityElement(children: .combine).accessibilityIdentifier("lowBattery")
    }

    private var unpairedCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Your band is not recording").font(Wha.font(15, 600))
            Text("It is no longer paired with this iPhone. If Wha is listed in Settings › Bluetooth, forget it there first.")
                .font(Wha.font(13)).foregroundStyle(Wha.muted).fixedSize(horizontal: false, vertical: true)
            Button("Pair the band again") {
                if !store.isSample { bracelet.forgetDevice() }
                store.path.append(.pairBand)
            }
            .buttonStyle(WhaPrimaryStyle()).accessibilityIdentifier("pairLost")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16).padding(.vertical, 14).whaCard(radius: 16)
        .padding(.top, 12)
    }

    private func card(_ todo: Todo) -> some View {
        TaskCard(todo: todo,
                 open: store.openTodo?.id == todo.id,
                 text: Binding(get: { store.text(of: todo) }, set: { store.drafts[todo.id] = $0 }),
                 busy: sending.contains(todo.id),
                 toggle: { open in withAnimation(.easeOut(duration: 0.15)) { store.open(open ? todo : nil) } },
                 skip: { withAnimation { store.skip(todo) } },
                 send: {
                     sending.insert(todo.id)
                     Task { await store.send(todo); sending.remove(todo.id) }
                 })
    }

    private func showsSuggestions(_ face: BandFace) -> Bool {
        // Without a band the journal of the account can still be asked.
        switch face.condition {
        case .listening, .notPaired: return store.online
        default: return false
        }
    }

    /// Three questions to tap: full rows with an arrow, so it is clear that they respond to touch.
    private var suggestions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Ask your journal").font(Wha.font(13, 600)).foregroundStyle(Wha.muted).padding(.leading, 2)
            ForEach(store.suggestions, id: \.self) { text in
                Button { store.used(suggestion: text); ask(text) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "sparkle").font(.system(size: 12, weight: .semibold)).foregroundStyle(Wha.accent)
                        Text(text).font(Wha.font(15)).multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(Wha.accent)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 9).frame(maxWidth: .infinity, minHeight: 46)
                    .background(Wha.card, in: RoundedRectangle(cornerRadius: 14))
                    .contentShape(RoundedRectangle(cornerRadius: 14))
                }
                .buttonStyle(.plain).accessibilityLabel(text).accessibilityIdentifier("suggestion")
            }
        }
        .padding(.bottom, 12)
        .task(id: store.suggestions) { store.noteSuggestionsShown() }
    }

    private var placeholder: String {
        if !store.online { return "Ask needs internet" }
        return chat.turns.isEmpty ? "Ask about anything" : "Ask a follow-up"
    }

    private func ask(_ text: String) { chat.ask(text, store: store) }
}

/// A task: a small module. Tapping shows the sentence heard and allows correcting before sending.
struct TaskCard: View {
    let todo: Todo
    let open: Bool
    @Binding var text: String
    var busy = false
    let toggle: (Bool) -> Void
    let skip: () -> Void
    let send: () -> Void

    private var empty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private var buttons: some View {
        HStack(spacing: 0) {
            Button(action: skip) {
                Image(systemName: "xmark").font(.system(size: 12, weight: .semibold)).foregroundStyle(Wha.muted)
                    .frame(width: 40, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityLabel("Skip \(text)").accessibilityIdentifier("skip")
            SendButton(busy: busy, label: "Send to your agent: \(text)", size: 30, action: send)
                .disabled(busy || empty).opacity(empty ? 0.45 : 1)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if open {
                if let quote = todo.quote {
                    Text("Heard: “\(quote)”").font(Wha.font(13)).foregroundStyle(Wha.muted)
                        .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("taskQuote")
                }
                TextField("", text: $text, prompt: Text("What should your agent do?").foregroundColor(Wha.muted), axis: .vertical)
                    .font(Wha.font(16)).tint(Wha.accent).lineLimit(1...6)
                    .padding(10).background(Wha.tile, in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityLabel("Task text").accessibilityIdentifier("taskEdit")
                HStack {
                    Button { toggle(false) } label: {
                        Text("Done").font(Wha.font(14)).foregroundStyle(Wha.accent).frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.plain).accessibilityIdentifier("taskDone")
                    Spacer(minLength: 0)
                    buttons
                }
            } else {
                HStack(spacing: 6) {
                    Text(text).font(Wha.font(16)).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .contentShape(Rectangle())
                        .onTapGesture { toggle(true) }
                        .accessibilityAction(named: "Edit") { toggle(true) }
                    buttons
                }
            }
        }
        .padding(.leading, 14).padding(.trailing, 4).padding(.vertical, 8).frame(minHeight: 62)
        .background(Wha.card.opacity(0.55), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(open ? Wha.accent.opacity(0.6) : Wha.bar.opacity(0.75)))
        .contentShape(RoundedRectangle(cornerRadius: 14))
        .onTapGesture { if !open { toggle(true) } }
        .accessibilityElement(children: .contain).accessibilityIdentifier("task")
    }
}

struct SendButton: View {
    var busy = false
    let label: String
    var size: CGFloat = 36
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Group {
                if busy { ProgressView().tint(Wha.onAccent) } else { Image(systemName: "arrow.up.right").font(.system(size: 13, weight: .bold)) }
            }
            .foregroundStyle(Wha.onAccent).frame(width: size, height: size).background(Wha.accent, in: Circle())
            .frame(width: 44, height: 44)
        }
        .buttonStyle(.plain).disabled(busy).accessibilityLabel(label).accessibilityIdentifier("send")
    }
}
