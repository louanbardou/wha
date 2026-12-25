import BraceletCore
import SwiftUI

private let paris = TimeZone(identifier: "Europe/Paris")!

/// Recordings by day.
struct ConversationsView: View {
    @EnvironmentObject private var store: WhaStore
    @State private var selected: Date?
    @State private var report: DayReport?
    @State private var loadedDay = ""
    @State private var swiped: String?
    @State private var confirmDay = false
    @State private var deleting = false
    @State private var deleteError: String?

    private static let span = 365
    private var today: Date { DayStrip.days(today: store.source.today, past: 0, future: 0, zone: paris)[0] }
    private var day: Date { selected ?? today }
    private var isFuture: Bool { day > today }
    private var dayKey: String { ParisDay.string(from: day) }

    private var cards: [RecordingCard] {
        guard loadedDay == dayKey, let report else { return [] }
        return report.recordingCards(hidden: store.hiddenConversations, zone: paris)
    }

    /// All the day's conversations, failed ones included: "Delete this day" removes them too.
    private var dayIDs: [Int] { loadedDay == dayKey ? (report?.conversations ?? []).compactMap(\.remoteID) : [] }

    private var dayName: String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_GB")
        format.timeZone = paris
        format.dateFormat = "EEEE d MMMM"
        return format.string(from: day)
    }

    var body: some View {
        ZStack {
            VStack(alignment: .leading, spacing: 0) {
                WhaBack(title: store.bandTitle) { store.path.removeLast() }.padding(.horizontal, 22)
                WhaTitle(text: "Recordings", size: 36).padding(.horizontal, 22).padding(.top, 10)
                ScrollViewReader { proxy in
                    VStack(spacing: 6) {
                        monthRow(proxy)
                        strip
                    }
                    // Coming back from a conversation, the chosen day stays centred.
                    .onAppear { proxy.scrollTo(day, anchor: .center) }
                }
                .padding(.top, 8)
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if loadedDay != dayKey {
                            ProgressView().tint(Wha.accent).frame(maxWidth: .infinity).padding(.top, 30)
                        } else if let failure = report?.failure {
                            Text(failure).font(Wha.font(15)).foregroundStyle(Wha.flame)
                            Button("Try again") { Task { await load() } }.buttonStyle(WhaOutlineStyle())
                        } else if cards.isEmpty {
                            Text(isFuture ? "This day hasn’t happened yet." : "Nothing recorded this day.").font(Wha.font(15)).foregroundStyle(Wha.muted)
                        }
                        if !cards.isEmpty {
                            VStack(spacing: 0) {
                                ForEach(Array(cards.enumerated()), id: \.element.key) { index, card in
                                    if index > 0 { WhaDivider(inset: 20) }
                                    SwipeRow(id: card.key, open: $swiped, title: card.title,
                                             tap: { open(card) },
                                             delete: card.target == nil ? nil : { withAnimation { store.delete(card) } }) {
                                        cardRow(card)
                                    }
                                }
                            }
                            .whaCard().clipShape(RoundedRectangle(cornerRadius: 24))
                        }
                    }
                    .padding(.horizontal, 22).padding(.top, 14).frame(maxWidth: .infinity, alignment: .leading)
                }
                .refreshable { await load() }
                if !dayIDs.isEmpty {
                    WhaQuietButton(title: "Delete this day") { deleteError = nil; confirmDay = true }
                        .padding(.horizontal, 22).padding(.bottom, 10)
                }
            }
            .padding(.top, 4)
            .accessibilityHidden(confirmDay)
            if confirmDay {
                WhaConfirm(title: "Delete \(dayName)?",
                           message: "Every conversation, summary and task from that day leaves your journal.",
                           keep: "Keep this day", destroy: "Delete this day", busy: deleting, error: deleteError,
                           onKeep: { confirmDay = false }) {
                    deleting = true
                    let target = day
                    let ids = dayIDs
                    Task {
                        do {
                            let count = try await store.deleteDay(target, ids: ids)
                            confirmDay = false
                            store.show(count == 1 ? "1 conversation deleted" : "\(count) conversations deleted")
                        } catch { deleteError = "Not everything was deleted. \(error.localizedDescription)" }
                        deleting = false
                    }
                }
            }
        }
        .whaScreen()
        .task(id: "\(dayKey) \(store.recordingsRevision)") { await load() }
    }

    private func load() async {
        let wanted = dayKey
        // A day to come has nothing to ask the server.
        if isFuture { report = DayReport(conversations: []); loadedDay = wanted; return }
        let value = await store.source.report(on: day)
        guard wanted == dayKey else { return }
        report = value
        loadedDay = wanted
    }

    private func monthRow(_ proxy: ScrollViewProxy) -> some View {
        HStack {
            Text(WhaText.month(day, today: today, zone: paris)).font(Wha.font(15)).foregroundStyle(Wha.muted)
                .accessibilityIdentifier("month")
            Spacer()
            if day != today {
                Button {
                    selected = nil; swiped = nil
                    withAnimation { proxy.scrollTo(today, anchor: .center) }
                } label: {
                    Text("Today").font(Wha.font(15, 600)).foregroundStyle(Wha.accent)
                        .frame(minWidth: 60, minHeight: 32, alignment: .trailing).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityLabel("Go to today").accessibilityIdentifier("backToToday")
            }
        }
        .frame(height: 32).padding(.horizontal, 22)
    }

    /// The past on the left, the future on the right. `day0` is today, `day1` yesterday, `dayAhead1` tomorrow.
    private var strip: some View {
        let days = DayStrip.days(today: store.source.today, past: Self.span, future: Self.span, zone: paris)
        return ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 8) {
                ForEach(Array(days.enumerated()), id: \.element) { index, date in
                    let back = Self.span - index
                    let on = date == day
                    Button { selected = date; swiped = nil } label: {
                        VStack(spacing: 4) {
                            Text(back == 0 ? "Today" : WhaText.shortWeekday(date, zone: paris)).font(Wha.font(12, on ? 600 : 400))
                                .foregroundStyle(on ? Wha.onAccent : Wha.muted)
                            Text(WhaText.dayNumber(date, zone: paris)).font(Wha.font(18, 600)).foregroundStyle(on ? Wha.onAccent : Wha.text)
                        }
                        .frame(width: 52, height: 68)
                        .background(on ? Wha.accent : Wha.card, in: RoundedRectangle(cornerRadius: 16))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel((back == 0 ? "Today, " : "") + WhaText.spokenDay(date, zone: paris))
                    .accessibilityAddTraits(on ? .isSelected : [])
                    .accessibilityIdentifier(back >= 0 ? "day\(back)" : "dayAhead\(-back)")
                }
            }
            .padding(.horizontal, 22)
        }
        .frame(height: 68)
    }

    /// A single local recording opens directly; the rest, on the card's screen.
    private func open(_ card: RecordingCard) {
        if !card.isBlock, card.conversations.count == 1 { store.path.append(.moment(card.conversations[0], day: day)) }
        else { store.path.append(.block(card, day: day)) }
    }

    /// A compact card: the themes, then the time and the number of conversations (56 pt).
    private func cardRow(_ card: RecordingCard) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(card.title).font(Wha.font(16)).lineLimit(1)
                Text(card.timeLine(zone: paris)).font(Wha.font(13)).foregroundStyle(Wha.muted).lineLimit(1)
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(Wha.muted)
        }
        .padding(.horizontal, 20).frame(minHeight: 56)
    }
}

/// A card of the Recordings screen: a block of the server's overview, or neighbouring conversations
/// grouped here (today, before the night).
struct RecordingCard: Identifiable, Hashable {
    static func == (a: RecordingCard, b: RecordingCard) -> Bool { a.key == b.key }
    func hash(into hasher: inout Hasher) { hasher.combine(key) }

    var key: String
    var title: String
    var start: Date
    var end: Date
    var recap = ""
    var points: [String] = []
    var conversations: [Conversation]
    var target: DeletionTarget?
    var isBlock: Bool
    var id: String { key }

    /// "08:35 to 09:10 · 4 conversations".
    func timeLine(zone: TimeZone) -> String {
        let span = "\(WhaText.clock(start, zone: zone)) to \(WhaText.clock(end, zone: zone))"
        let n = conversations.count
        return n == 0 ? span : "\(span) · \(n) conversation\(n == 1 ? "" : "s")"
    }
}

extension DayReport {
    /// The day's cards: the server's blocks when they exist, otherwise a local grouping. Conversations
    /// whose transcription failed, and those being deleted, are not included.
    func recordingCards(hidden: Set<String>, zone: TimeZone) -> [RecordingCard] {
        func usable(_ list: [Conversation]) -> [Conversation] {
            list.filter { !hidden.contains($0.rowKey) && !TranscriptionFailure.isFailed(title: $0.title, summary: $0.summary) }
        }
        var cards: [RecordingCard] = []
        for block in overview where !hidden.contains(block.deletionTarget.key) {
            let members = usable(block.conversations)
            let subjects = RecordingGroups.unique(block.subjects.filter { !TranscriptionFailure.isFailedText($0) })
            if !block.conversations.isEmpty && members.isEmpty { continue }
            // Like the server: a block with no usable topic is only noise.
            if subjects.isEmpty { continue }
            var title = RecordingGroups.title(themes: subjects)
            if title.isEmpty && !TranscriptionFailure.isFailedText(block.title) { title = block.title }
            if title.isEmpty { title = RecordingGroups.title(themes: members.map(\.title)) }
            let recap = TranscriptionFailure.isFailedText(block.recap) ? "" : block.recap
            cards.append(RecordingCard(key: block.deletionTarget.key, title: title.isEmpty ? "Conversations" : title,
                                       start: block.start, end: block.end, recap: recap,
                                       points: block.points.map(\.text).filter { !TranscriptionFailure.isFailedText($0) },
                                       conversations: members, target: block.deletionTarget, isBlock: true))
        }
        if !cards.isEmpty { return cards.sorted { $0.start < $1.start } }
        let list = usable(conversations)
        let entries = list.enumerated().map { index, item in
            RecordingEntry(id: index, start: item.start, end: item.start.addingTimeInterval(Double(item.minutes) * 60), title: item.title)
        }
        return RecordingGroups.make(entries).map { group in
            let members = group.members.map { list[$0] }
            let ids = members.compactMap(\.remoteID)
            let target: DeletionTarget? = ids.isEmpty ? nil : .conversations(ids)
            return RecordingCard(key: target?.key ?? members[0].rowKey, title: group.title.isEmpty ? "Conversations" : group.title,
                                 start: group.start, end: group.end, conversations: members, target: target, isBlock: false)
        }
    }
}

/// A conversation in a list (screen of a card).
struct ConversationRow: View {
    let item: Conversation
    let zone: TimeZone

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(Wha.font(16)).lineLimit(1)
                Text(item.summary).font(Wha.font(13)).foregroundStyle(Wha.muted).lineLimit(1)
            }
            Spacer(minLength: 4)
            Text(WhaText.clock(item.start, zone: zone)).font(Wha.font(14)).foregroundStyle(Wha.muted)
        }
        .padding(.horizontal, 20).frame(minHeight: 60)
    }
}

/// A card's screen: its summary, its points and its conversations, each opening its detail.
struct RecordingBlockView: View {
    @EnvironmentObject private var store: WhaStore
    let card: RecordingCard
    let day: Date
    @State private var swiped: String?

    private var items: [Conversation] { card.conversations.filter { !store.hiddenConversations.contains($0.rowKey) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            WhaBack(title: "Recordings") { store.path.removeLast() }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 8) {
                        WhaTitle(text: card.title, size: 30)
                        Text(card.timeLine(zone: paris)).font(Wha.font(14)).foregroundStyle(Wha.muted)
                    }
                    if !card.recap.isEmpty {
                        Text(card.recap).font(Wha.font(17)).lineSpacing(5).foregroundStyle(Wha.body)
                    }
                    if !card.points.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(card.points, id: \.self) { point in
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text("•").foregroundStyle(Wha.muted)
                                    Text(point).font(Wha.font(15)).lineSpacing(3).foregroundStyle(Wha.body)
                                }
                            }
                        }
                    }
                    if !items.isEmpty {
                        VStack(spacing: 0) {
                            ForEach(Array(items.enumerated()), id: \.element.rowKey) { index, item in
                                if index > 0 { WhaDivider(inset: 20) }
                                SwipeRow(id: item.rowKey, open: $swiped, title: item.title,
                                         tap: { store.path.append(.moment(item, day: day)) },
                                         delete: item.deletionTarget == nil ? nil : { withAnimation { store.delete(item) } }) {
                                    ConversationRow(item: item, zone: paris)
                                }
                            }
                        }
                        .whaCard().clipShape(RoundedRectangle(cornerRadius: 24))
                    }
                }
                .padding(.top, 10).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 22).padding(.top, 4).padding(.bottom, 10)
        .whaScreen()
    }
}

/// Swiping left reveals "Delete"; the accessibility action and the long press do the same.
struct SwipeRow<Content: View>: View {
    let id: String
    @Binding var open: String?
    let title: String
    let tap: () -> Void
    let delete: (() -> Void)?
    @ViewBuilder let content: Content
    @State private var drag: CGFloat = 0
    private let width: CGFloat = 96

    private var offset: CGFloat { min(max((open == id ? -width : 0) + drag, delete == nil ? 0 : -width * 1.6), 0) }

    var body: some View {
        ZStack(alignment: .trailing) {
            if offset < 0, let delete {
                Button { open = nil; delete() } label: {
                    Label("Delete", systemImage: "trash").font(Wha.font(15, 600)).foregroundStyle(.white)
                        .frame(width: max(width, -offset)).frame(maxHeight: .infinity).background(Wha.danger)
                }
                .buttonStyle(.plain).accessibilityLabel("Delete \(title)").accessibilityIdentifier("swipeDelete")
            }
            content
                .background(Wha.card)
                .contentShape(Rectangle())
                .offset(x: offset)
                .onTapGesture { if open != nil { withAnimation { open = nil } } else { tap() } }
                .gesture(
                    DragGesture(minimumDistance: 18)
                        .onChanged { if abs($0.translation.width) > abs($0.translation.height) { drag = $0.translation.width } }
                        .onEnded { _ in
                            let end = offset
                            withAnimation(.easeOut(duration: 0.2)) {
                                drag = 0
                                open = end < -width / 2 ? id : nil
                            }
                        }, including: delete == nil ? .subviews : .all)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isButton)
                .accessibilityIdentifier("recording")
                .accessibilityAction { tap() }
                .accessibilityActions { if let delete { Button("Delete") { delete() } } }
                .contextMenu { if let delete { Button("Delete", role: .destructive) { delete() } } }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// One conversation.
struct MomentView: View {
    @EnvironmentObject private var store: WhaStore
    let conversation: Conversation
    let day: Date
    @State private var detail: ConversationDetail?
    @State private var failure: String?
    @State private var sending: Set<String> = []
    @State private var sent: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            WhaBack(title: "Recordings") { store.path.removeLast() }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 8) {
                        WhaTitle(text: conversation.title, size: 34)
                        Text("\(WhaText.clock(conversation.start, zone: paris)) · \(conversation.minutes) min")
                            .font(Wha.font(14)).foregroundStyle(Wha.muted)
                    }
                    Text(SafeAnswer.attributed(detail?.summary ?? conversation.summary)).font(Wha.font(17)).lineSpacing(5)
                        .foregroundStyle(Wha.body)
                    if let detail {
                        if !detail.tasks.isEmpty {
                            WhaDivider(inset: 0)
                            ForEach(detail.tasks, id: \.self) { task($0) }
                        }
                        if !detail.excerpts.isEmpty {
                            WhaDivider(inset: 0)
                            ForEach(Array(detail.excerpts.enumerated()), id: \.offset) { _, line in excerpt(line) }
                        }
                    } else if let failure {
                        Text(failure).font(Wha.font(15)).foregroundStyle(Wha.flame)
                        Button("Try again") { Task { await load() } }.buttonStyle(WhaOutlineStyle())
                    } else {
                        ProgressView().tint(Wha.accent).frame(maxWidth: .infinity)
                    }
                }
                .padding(.top, 10).frame(maxWidth: .infinity, alignment: .leading)
            }
            if conversation.deletionTarget != nil {
                HStack {
                    Spacer()
                    Button { store.delete(conversation); store.path.removeLast() } label: {
                        Text("Delete").font(Wha.font(15)).foregroundStyle(Wha.muted).frame(minWidth: 60, minHeight: 44)
                    }
                    .buttonStyle(.plain).accessibilityIdentifier("deleteMoment")
                }
            }
        }
        .padding(.horizontal, 22).padding(.top, 4).padding(.bottom, 10)
        .whaScreen()
        .task { await load() }
    }

    private func load() async {
        failure = nil
        if let ready = conversation.detail { detail = ready; return }
        guard let id = conversation.remoteID, conversation.hasRemoteDetail else {
            detail = ConversationDetail(summary: conversation.summary, tasks: [], excerpts: [])
            return
        }
        do { detail = try await store.source.detail(id: id) }
        catch { failure = store.online ? "This conversation couldn’t be loaded." : "You are offline." }
    }

    private func task(_ text: String) -> some View {
        HStack(spacing: 12) {
            Text(text).font(Wha.font(18)).frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
            if sent.contains(text) {
                Image(systemName: "checkmark").foregroundStyle(Wha.accent).frame(width: 44, height: 44).accessibilityLabel("Sent")
            } else {
                SendButton(busy: sending.contains(text), label: "Send to your agent: \(text)") {
                    sending.insert(text)
                    Task {
                        if await store.sendText(text) { sent.insert(text) }
                        sending.remove(text)
                    }
                }
            }
        }
        .frame(minHeight: 48)
    }

    /// The transcription does not tell voices apart: all sentences are on the same side.
    private func excerpt(_ line: String) -> some View {
        let parts = line.components(separatedBy: "  ")
        let time = parts.count > 1 ? parts[0] : nil
        let text = parts.count > 1 ? parts.dropFirst().joined(separator: "  ") : line
        return VStack(alignment: .leading, spacing: 4) {
            if let time { Text(time).font(Wha.font(12)).foregroundStyle(Wha.muted).padding(.leading, 12) }
            Text(text).font(Wha.font(15)).lineSpacing(3).textSelection(.enabled)
                .padding(.horizontal, 14).padding(.vertical, 10).whaCard(radius: 20)
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 36)
    }
}
