import AVFoundation
import BraceletCore
import Speech
import SwiftUI
import UIKit

/// The chat thread: one question at a time, which can be stopped, asked again or corrected.
@MainActor
final class ChatModel: ObservableObject {
    struct Turn: Identifiable {
        let id = UUID()
        var question: String
        var asked = Date()
        var exchange: AskExchange?
        var error: String?
        var stopped = false
        /// Second message of a send to the agent: "Sent…".
        var delivery: String?
        var waiting: Bool { exchange == nil && error == nil && !stopped }
    }

    @Published var turns: [Turn] = []
    @Published var draft = ""
    private var running: [UUID: Task<Void, Never>] = [:]
    private var watching: [Task<Void, Never>] = []

    var busy: Bool { turns.last?.waiting ?? false }

    func ask(_ text: String, store: WhaStore) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // What is typed stays in the bar as long as the previous question is pending.
        guard !clean.isEmpty, !busy else { return }
        if draft.trimmingCharacters(in: .whitespacesAndNewlines) == clean { draft = "" }
        let history = turns.compactMap { turn in
            turn.exchange.map { AskThread.Turn(question: turn.question, answer: SafeAnswer.plain($0.answer)) }
        }
        let turn = Turn(question: clean)
        turns.append(turn)
        let source = store.source, web = store.searchWeb
        running[turn.id] = Task {
            defer { running[turn.id] = nil }
            do {
                let exchange = try await source.ask(clean, web: web, id: turn.id, history: history)
                guard !Task.isCancelled else { return }
                update(turn.id) { $0.exchange = exchange }
                if let task = exchange.agentTask { follow(task, turn: turn.id, source: source) }
            } catch {
                guard !Task.isCancelled else { return }
                let message = store.online ? error.localizedDescription : "Ask needs internet."
                update(turn.id) { $0.error = message }
            }
        }
    }

    func stop(store: WhaStore) {
        guard let turn = turns.last, turn.waiting else { return }
        running.removeValue(forKey: turn.id)?.cancel()
        update(turn.id) { $0.stopped = true }
        let source = store.source
        Task { await source.cancelAsk(turn.id) }
    }

    func retry(_ turn: Turn, store: WhaStore) {
        guard !busy else { return }
        turns.removeAll { $0.id == turn.id }
        ask(turn.question, store: store)
    }

    /// Puts the question back in the bar to correct it.
    func edit(_ turn: Turn, store: WhaStore) {
        if turn.waiting { stop(store: store) }
        draft = turn.question
        turns.removeAll { $0.id == turn.id }
    }

    func close(store: WhaStore) {
        stop(store: store)
        watching.forEach { $0.cancel() }
        watching = []
        turns = []
    }

    private func follow(_ task: String, turn: UUID, source: any ConversationDataSource) {
        watching.append(Task {
            for _ in 0..<180 {
                try? await Task.sleep(for: .seconds(5))
                if Task.isCancelled { return }
                if let message = await source.agentDelivery(task) {
                    update(turn) { $0.delivery = message }
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    return
                }
            }
            update(turn) { $0.delivery = "Not confirmed yet. Your request is kept on your server and will leave when it can." }
        })
    }

    private func update(_ id: UUID, _ change: (inout Turn) -> Void) {
        if let i = turns.firstIndex(where: { $0.id == id }) { change(&turns[i]) }
    }
}

/// The answer comes from a model: only bold is interpreted.
enum SafeAnswer {
    static func attributed(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        var value = (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
        for run in value.runs where run.link != nil { value[run.range].link = nil }
        return value
    }

    static func plain(_ text: String) -> String { String(attributed(text).characters) }
}

/// Apple dictation, on the iPhone when the language allows it. It appends to the existing text and carries on
/// after silences, until it is stopped.
@MainActor
final class Dictation: ObservableObject {
    @Published private(set) var listening = false
    @Published var problem: String?
    private let engine = AVAudioEngine()
    private let feed = Feed()
    private var task: SFSpeechRecognitionTask?
    private var words = DictationText()
    private var update: (String) -> Void = { _ in }
    private var round = 0
    private var emptyRounds = 0

    /// The microphone feeds the current request, replaced without cutting the engine.
    private final class Feed: @unchecked Sendable {
        private let lock = NSLock()
        private var request: SFSpeechAudioBufferRecognitionRequest?
        func set(_ new: SFSpeechAudioBufferRecognitionRequest?) { lock.lock(); request?.endAudio(); request = new; lock.unlock() }
        func append(_ buffer: AVAudioPCMBuffer) { lock.lock(); request?.append(buffer); lock.unlock() }
    }

    func start(after text: String, _ update: @escaping (String) -> Void) {
        guard !listening else { return }
        problem = nil
        SFSpeechRecognizer.requestAuthorization { status in
            AVAudioApplication.requestRecordPermission { mic in
                Task { @MainActor in
                    guard status == .authorized, mic else { self.problem = "Allow the microphone and speech recognition in Settings."; return }
                    self.begin(after: text, update)
                }
            }
        }
    }

    private func begin(after text: String, _ update: @escaping (String) -> Void) {
        guard !listening, let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else {
            if !listening { problem = "Dictation is not available." }
            return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement, options: .duckOthers)
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0 else { throw CocoaError(.featureUnsupported) }
            let feed = feed
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in feed.append(buffer) }
            words = DictationText(already: text)
            self.update = update
            emptyRounds = 0
            listening = true
            listen(recognizer)
            engine.prepare()
            try engine.start()
        } catch {
            problem = "Dictation could not start."
            stop()
        }
    }

    private func listen(_ recognizer: SFSpeechRecognizer) {
        round += 1
        let mine = round
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        request.addsPunctuation = true
        feed.set(request)
        var heard = false
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let closes = result?.speechRecognitionMetadata != nil
            let end = error != nil || result?.isFinal == true
            Task { @MainActor in
                // A replaced or stopped task no longer touches the text.
                guard let self, self.listening, mine == self.round else { return }
                if let text, !text.isEmpty {
                    heard = true
                    self.words.hear(text, closesUtterance: closes)
                    self.update(self.words.text)
                }
                if end {
                    self.words.commit()
                    self.emptyRounds = heard ? 0 : self.emptyRounds + 1
                    if self.emptyRounds < 3 { self.listen(recognizer) } else { self.stop() }
                }
            }
        }
    }

    func stop() {
        listening = false
        round += 1
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        feed.set(nil)
        task?.cancel()
        task = nil
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        try? session.setCategory(.soloAmbient)
    }
}

struct AskBar: View {
    @ObservedObject var chat: ChatModel
    let placeholder: String
    var enabled = true
    let submit: (String) -> Void
    let stop: () -> Void
    @StateObject private var dictation = Dictation()
    @Environment(\.scenePhase) private var scenePhase

    private var empty: Bool { chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let problem = dictation.problem { Text(problem).font(Wha.font(13)).foregroundStyle(Wha.flame) }
            if dictation.listening { Text("Listening. Tap ■ when you are done.").font(Wha.font(13)).foregroundStyle(Wha.muted) }
            HStack(alignment: .bottom, spacing: 8) {
                TextField("", text: $chat.draft, prompt: Text(placeholder).foregroundColor(Wha.muted), axis: .vertical)
                    .font(Wha.font(16)).lineLimit(1...6).disabled(!enabled)
                    .padding(.vertical, 14)
                    .accessibilityIdentifier("askField")
                if dictation.listening {
                    round("stop.fill", label: "Stop dictation", id: "dictationStop") { dictation.stop() }
                } else {
                    if !chat.busy && !empty { quiet("mic", label: "Add by voice", id: "dictate") { dictate() } }
                    if chat.busy {
                        round("stop.fill", label: "Stop the answer", id: "askButton", action: stop)
                    } else if empty {
                        round("mic", label: "Ask by voice", id: "askButton") { dictate() }
                    } else {
                        round("arrow.up", label: "Ask", id: "askButton") {
                            // Message sent: the keyboard is put away to show the answer.
                            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                            submit(chat.draft)
                        }
                    }
                }
            }
            .padding(.leading, 20).padding(6)
            .background(Wha.card, in: RoundedRectangle(cornerRadius: 30))
            .overlay(RoundedRectangle(cornerRadius: 30).strokeBorder(Wha.line))
        }
        .onChange(of: scenePhase) { _, phase in if phase != .active && dictation.listening { dictation.stop() } }
        .onDisappear { if dictation.listening { dictation.stop() } }
    }

    private func dictate() { dictation.start(after: chat.draft) { chat.draft = $0 } }

    private func round(_ symbol: String, label: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 17, weight: .semibold)).foregroundStyle(Wha.onAccent)
                .frame(width: 48, height: 48).background(Wha.accent, in: Circle())
        }
        .buttonStyle(.plain).disabled(!enabled).opacity(enabled ? 1 : 0.45)
        .accessibilityLabel(label).accessibilityIdentifier(id)
    }

    private func quiet(_ symbol: String, label: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 17)).foregroundStyle(Wha.muted)
                .frame(width: 40, height: 48).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(!enabled).accessibilityLabel(label).accessibilityIdentifier(id)
    }
}

/// The answer, its sources, and what can be entrusted to the agent from it. Follow-ups go below.
struct AnswerThread: View {
    @EnvironmentObject private var store: WhaStore
    @ObservedObject var chat: ChatModel
    @State private var chosen: String?
    @State private var sent = false
    @State private var opened: Set<UUID> = []
    @State private var sendingChoice = false

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            Button { chat.close(store: store) } label: {
                Image(systemName: "xmark").font(.system(size: 15, weight: .semibold)).foregroundStyle(Wha.muted)
                    .frame(width: 44, height: 40).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityLabel("Back to your list").accessibilityIdentifier("closeAnswer")
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        ForEach(chat.turns) { turn in view(turn, last: turn.id == chat.turns.last?.id).id(turn.id) }
                        Color.clear.frame(height: 1).id("end")
                    }
                }
                .onChange(of: chosen) { _, _ in withAnimation { proxy.scrollTo("end") } }
                .onChange(of: chat.turns.count) { _, _ in
                    chosen = nil; sent = false
                    withAnimation { proxy.scrollTo("end") }
                }
                // An answer arrives: show its beginning, not its end.
                .onChange(of: chat.turns.last?.exchange?.answer) { _, answer in
                    if answer != nil, let id = chat.turns.last?.id { withAnimation { proxy.scrollTo(id, anchor: .top) } }
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .padding(.top, 6).padding(.bottom, 8)
    }

    private func view(_ turn: ChatModel.Turn, last: Bool) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            bubble(turn.question)
                .contextMenu {
                    Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = turn.question }
                    Button("Edit", systemImage: "pencil") { chat.edit(turn, store: store) }
                }
            if let exchange = turn.exchange {
                answer(exchange.answer)
                tools(turn, exchange, last: last)
                if exchange.agentTask != nil { delivery(turn) }
                if !exchange.sources.isEmpty {
                    sources(turn, exchange, action: last && chosen == nil && exchange.agentTask == nil)
                }
                if last && exchange.agentTask == nil { choice(exchange) }
            } else if let error = turn.error {
                Text(error).font(Wha.font(16)).foregroundStyle(Wha.flame)
                again(turn, "Try again")
            } else if turn.stopped {
                Text("Stopped.").font(Wha.font(15)).foregroundStyle(Wha.muted).accessibilityIdentifier("stopped")
                again(turn, "Ask again")
            } else {
                waiting(turn)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func waiting(_ turn: ChatModel.Turn) -> some View {
        TimelineView(.periodic(from: turn.asked, by: 1)) { context in
            let seconds = max(0, Int(context.date.timeIntervalSince(turn.asked)))
            HStack(spacing: 10) {
                ProgressView().tint(Wha.accent)
                Text(seconds < 20 ? "Looking through your day…" : "Still looking… \(seconds) s")
                    .font(Wha.font(15)).foregroundStyle(Wha.muted).monospacedDigit()
            }
        }
    }

    private func again(_ turn: ChatModel.Turn, _ title: String) -> some View {
        HStack(spacing: 10) {
            Button(title) { chat.retry(turn, store: store) }.buttonStyle(WhaOutlineStyle())
            Button("Edit") { chat.edit(turn, store: store) }.buttonStyle(WhaOutlineStyle())
        }
    }

    private func tools(_ turn: ChatModel.Turn, _ exchange: AskExchange, last: Bool) -> some View {
        HStack(spacing: 4) {
            icon("doc.on.doc", "Copy answer") { UIPasteboard.general.string = SafeAnswer.plain(exchange.answer) }
            // Asking again for a send to the agent would send it twice.
            if last && exchange.agentTask == nil { icon("arrow.clockwise", "Ask again") { chat.retry(turn, store: store) } }
        }
        .padding(.top, -10).padding(.leading, -10)
    }

    private func icon(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 14)).foregroundStyle(Wha.muted).frame(width: 40, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel(label)
    }

    @ViewBuilder
    private func delivery(_ turn: ChatModel.Turn) -> some View {
        if let message = turn.delivery {
            Text(SafeAnswer.attributed(message)).font(Wha.font(17)).lineSpacing(5).textSelection(.enabled)
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Wha.line))
                .accessibilityIdentifier("delivery")
        } else {
            HStack(spacing: 10) {
                ProgressView().tint(Wha.accent)
                Text("Preparing your message…").font(Wha.font(15)).foregroundStyle(Wha.muted)
            }
        }
    }

    private func bubble(_ text: String) -> some View {
        Text(text).font(Wha.font(16)).padding(.horizontal, 18).padding(.vertical, 14).whaCard(radius: 20)
            .frame(maxWidth: .infinity, alignment: .trailing).padding(.leading, 40)
    }

    /// The answering sentence in large type, then one line per point, the time on the right.
    private func answer(_ text: String) -> some View {
        let blocks = Array(textBlocks(text).enumerated())
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(blocks, id: \.offset) { index, block in
                switch block {
                case .heading(let title):
                    Text(SafeAnswer.attributed(title)).font(Wha.font(13, 600)).foregroundStyle(Wha.muted)
                        .padding(.top, 14).padding(.bottom, 2)
                case .paragraph(let words):
                    Text(SafeAnswer.attributed(words)).font(index == 0 ? Wha.font(19, 600) : Wha.font(16))
                        .lineSpacing(4).fixedSize(horizontal: false, vertical: true)
                        .padding(.top, index == 0 ? 0 : 10)
                case .item(_, let words):
                    let row = splitWhen(words)
                    VStack(spacing: 0) {
                        if index > 0 { Rectangle().fill(Wha.line).frame(height: 1) }
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text(SafeAnswer.attributed(row.text)).font(Wha.font(16)).lineSpacing(3)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                            if let when = row.when {
                                Text(when).font(Wha.font(13)).foregroundStyle(Wha.muted).monospacedDigit()
                            }
                        }
                        .padding(.vertical, 11)
                    }
                    .padding(.top, index > 0 && isParagraph(blocks[index - 1].element) ? 14 : 0)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
        .accessibilityElement(children: .contain).accessibilityIdentifier("answer")
    }

    private func isParagraph(_ block: TextBlock) -> Bool {
        if case .paragraph = block { return true }
        return false
    }

    /// Quotes stay folded; a single button to entrust the follow-up to the agent.
    private func sources(_ turn: ChatModel.Turn, _ exchange: AskExchange, action: Bool) -> some View {
        let shown = Array(exchange.sources.prefix(3))
        let open = opened.contains(turn.id)
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button {
                    withAnimation { if open { opened.remove(turn.id) } else { opened.insert(turn.id) } }
                } label: {
                    HStack(spacing: 6) {
                        Text(shown.count == 1 ? "1 source" : "\(shown.count) sources")
                        Image(systemName: open ? "chevron.up" : "chevron.down").font(.system(size: 11, weight: .semibold))
                    }
                    .font(Wha.font(14)).foregroundStyle(Wha.muted).frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityIdentifier("sources")
                Spacer()
                if action, let first = self.actions(exchange).first {
                    Button { chosen = first; sent = false } label: {
                        Text("Send to your agent").font(Wha.font(14, 600)).padding(.horizontal, 14).frame(minHeight: 40)
                            .background(Wha.card, in: Capsule()).overlay(Capsule().strokeBorder(Wha.line))
                    }
                    .buttonStyle(.plain).accessibilityIdentifier("action")
                }
            }
            if open {
                ForEach(shown) { quote in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(quote.web ? quote.when : "Heard \(quote.when)").font(Wha.font(13)).foregroundStyle(Wha.muted)
                        Text(quote.text).font(Wha.font(15)).foregroundStyle(Wha.muted).lineLimit(3)
                    }
                }
            }
        }
    }

    /// Today's tasks the answer talks about; failing that, the answer itself.
    private func actions(_ exchange: AskExchange) -> [String] {
        let words = Set((exchange.question + " " + exchange.answer).lowercased().split { !$0.isLetter }.filter { $0.count > 3 }.map(String.init))
        let related = store.todos.filter { todo in todo.text.lowercased().split { !$0.isLetter }.contains { words.contains(String($0)) } }
        return related.isEmpty ? ["Send this to your agent"] : related.prefix(2).map(\.text)
    }

    @ViewBuilder
    private func choice(_ exchange: AskExchange) -> some View {
        if let chosen {
            bubble(chosen)
            if sent {
                Text("Sent to your agent.").font(Wha.font(17)).accessibilityIdentifier("sentLine")
            } else {
                let request = chosen == "Send this to your agent" ? "\(exchange.question)\n\(SafeAnswer.plain(exchange.answer))" : chosen
                VStack(alignment: .leading, spacing: 12) {
                    Text("For your agent").font(Wha.font(13)).foregroundStyle(Wha.muted)
                    Text("“\(request)”").font(Wha.font(16)).lineSpacing(3).lineLimit(6)
                    Button {
                        sendingChoice = true
                        Task {
                            let ok = await store.sendText(request)
                            if ok, let todo = store.todos.first(where: { $0.text == chosen }) { store.skip(todo) }
                            sent = ok; sendingChoice = false
                        }
                    } label: { if sendingChoice { ProgressView().tint(Wha.onAccent) } else { Text("Send to agent") } }
                    .buttonStyle(WhaPrimaryStyle()).disabled(sendingChoice).accessibilityIdentifier("confirmSend")
                }
                .padding(16).overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Wha.line))
            }
        }
    }
}
