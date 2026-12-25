import SwiftUI

/// Funnel: microphone listening → sent to the phone → kept by FireRedVAD, hour by hour or day by day.
struct UsageHistoryView: View {
    private enum Mode: String, CaseIterable { case hours = "Hour by hour", days = "Day by day" }

    @Environment(\.conversationSource) private var source
    @State private var mode = Mode.hours
    @State private var days: [DayUsage] = []
    @State private var selected: Date?
    @State private var hours: [HourActivity] = []
    @State private var failure: String?
    @State private var loading = true

    private static let dayLabel: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Europe/Paris")
        f.dateFormat = "EEE MMM d"
        return f
    }()

    private var index: Int? { days.firstIndex { $0.date == selected } }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                Picker("View", selection: $mode) {
                    ForEach(Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                if let failure {
                    EmptyStateCard(title: "Couldn’t load", detail: failure)
                } else if loading {
                    ProgressView().tint(.white).frame(maxWidth: .infinity)
                } else if days.isEmpty {
                    EmptyStateCard(title: "No data yet", detail: "The funnel appears once recordings reach the server.")
                } else if mode == .hours {
                    hourList
                } else {
                    dayList
                }
                Text("Listening: time the band’s microphone was on, silences included. Sent: audio it sent to the iPhone (counted once it reaches the server). Kept: speech the wha. server keeps. Nothing is deleted yet. Listening time is logged from this version on; earlier audio is not compared. Paris time.")
                    .textStyle(12.5, .regular, Theme.textMuted)
            }
            .padding(Theme.margin)
        }
        .darkList(title: "Efficiency")
        .task {
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(for: .seconds(30))
            }
        }
        .task(id: selected) {
            hours = []
            await loadHours()
        }
    }

    private func load() async {
        do {
            let fresh = try await source.history()
            days = fresh
            failure = nil
            if selected == nil { selected = fresh.last?.date } else { await loadHours() }
        } catch {
            if days.isEmpty { failure = error.localizedDescription }
        }
        loading = false
    }

    private func loadHours() async {
        guard let selected else { return }
        let report = await source.report(on: selected)
        if !Task.isCancelled, report.failure == nil { hours = report.hours }
    }

    @ViewBuilder private var hourList: some View {
        if let i = index {
            HStack {
                arrow("‹", "Previous day", enabled: i > 0) { selected = days[i - 1].date }
                Spacer()
                Text(Self.dayLabel.string(from: days[i].date)).textStyle(17, .bold)
                Spacer()
                arrow("›", "Next day", enabled: i < days.count - 1) { selected = days[i + 1].date }
            }
            FunnelRow(title: "Whole day", funnel: days[i].funnel, unlogged: days[i].receivedSeconds, highlighted: true)
        }
        // Most recent hour first.
        ForEach(hours.filter { !$0.funnel.isEmpty || $0.receivedSeconds > 0 }.reversed()) { h in
            FunnelRow(title: String(format: "%02d:00 – %02d:00", h.hour, (h.hour + 1) % 24), funnel: h.funnel,
                      unlogged: h.receivedSeconds)
        }
    }

    @ViewBuilder private var dayList: some View {
        Text("Tap a day to see its hours.").textStyle(13, .regular, Theme.textMuted)
        ForEach(days.reversed()) { d in
            Button {
                selected = d.date
                mode = .hours
            } label: {
                FunnelRow(title: Self.dayLabel.string(from: d.date), funnel: d.funnel, unlogged: d.receivedSeconds)
            }
            .buttonStyle(.plain)
        }
    }

    private func arrow(_ symbol: String, _ label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(symbol).font(.system(size: 19, weight: .bold)).foregroundStyle(Theme.text)
                .frame(width: 44, height: 44).background(Theme.card, in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .accessibilityLabel(label)
    }
}

/// Three nested bars and the two ratios.
struct FunnelRow: View {
    let title: String
    let funnel: Funnel
    /// All the sound received over the period, even without a known listening time.
    var unlogged: Double = 0
    var highlighted = false

    private static func minutes(_ seconds: Double) -> String {
        seconds < 60 ? "\(Int(seconds.rounded())) s" : String(format: "%.1f min", seconds / 60)
    }

    private static func percent(_ part: Double, of whole: Double) -> String {
        guard whole > 0 else { return "—" }
        let value = 100 * part / whole
        return value > 0 && value < 1 ? "<1%" : "\(Int(value.rounded()))%"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).textStyle(16, .bold)
            if funnel.listened > 0 {
                stage("Listening", funnel.listened, Theme.track)
                ratio("sent to the phone", Self.percent(funnel.sent, of: funnel.listened))
                stage("Sent", funnel.sent, Theme.accent)
                ratio("kept as speech", Self.percent(funnel.kept, of: funnel.sent))
                stage("Kept", funnel.kept, Theme.green)
            } else {
                Text("Listening time not logged · \(Self.minutes(unlogged)) received")
                    .textStyle(13, .regular, Theme.textMuted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            if highlighted { RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Theme.accent.opacity(0.5)) }
        }
        .accessibilityElement(children: .combine)
    }

    private func stage(_ name: String, _ seconds: Double, _ color: Color) -> some View {
        HStack(spacing: 8) {
            Text(name).textStyle(13, .regular, Theme.textSoft).frame(width: 62, alignment: .leading)
            GeometryReader { g in
                // Funnel: each bar is centred, its width proportional to the listening time.
                Capsule().fill(color)
                    .frame(width: seconds > 0 ? max(g.size.width * min(seconds / funnel.listened, 1), 4) : 0)
                    .frame(maxWidth: .infinity)
            }
            .frame(height: 14)
            Text(Self.minutes(seconds)).textStyle(13, .bold).frame(width: 66, alignment: .trailing)
        }
    }

    private func ratio(_ label: String, _ value: String) -> some View {
        Text("↓ \(value) \(label)").textStyle(13, .regular, Theme.accent).frame(maxWidth: .infinity)
    }
}
