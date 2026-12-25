import BraceletCore
import SwiftUI

private let paris = TimeZone(identifier: "Europe/Paris")!

/// The band.
struct BandView: View {
    @EnvironmentObject private var store: WhaStore
    @EnvironmentObject private var bracelet: BraceletManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var blink = false
    @State private var streak = 0
    @State private var renaming = false
    @State private var draft = ""

    var body: some View {
        WithBandFace { face, now in
            ScrollView {
                VStack(spacing: 0) {
                    ZStack(alignment: .topTrailing) {
                        BandImage(width: 150, height: 210, dimmed: face.condition.isPaused).frame(maxWidth: .infinity).padding(.top, 8)
                        Button { store.path = [] } label: { Text("Done").font(Wha.font(16, 600)).foregroundStyle(Wha.accent).frame(minWidth: 44, minHeight: 44) }
                            .buttonStyle(.plain).padding(.trailing, 22).accessibilityIdentifier("done")
                    }
                    VStack(spacing: 14) {
                        heading(face, now)
                        controls(face)
                        menu
                    }
                    .padding(.horizontal, 22).padding(.top, 10)
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .safeAreaInset(edge: .bottom) {
                if !face.condition.isPaused { battery(face) }
            }
        }
        .whaScreen(Wha.black)
        .alert("Name your band", isPresented: $renaming) {
            TextField("Name", text: $draft)
            Button("Save") { store.bandName = draft.trimmingCharacters(in: .whitespacesAndNewlines) }
            Button("Cancel", role: .cancel) {}
        }
        .task {
            if let history = try? await store.source.history() { streak = StreakView.streak(history, today: store.source.today).current }
        }
    }

    private func heading(_ face: BandFace, _ now: Date) -> some View {
        VStack(spacing: 6) {
            if case .paused(let end) = face.condition {
                WhaTitle(text: "Paused", size: 30)
                Text("\(WhaText.minutesLeft(until: end, now: now)) min left").font(Wha.font(15)).foregroundStyle(Wha.muted)
                    .accessibilityIdentifier("bandStatus")
            } else {
                Button { draft = store.bandName; renaming = true } label: {
                    WhaTitle(text: store.bandTitle, size: 30).multilineTextAlignment(.center).lineLimit(2)
                }
                .buttonStyle(.plain).accessibilityHint("Rename your band").accessibilityIdentifier("bandTitle")
                HStack(spacing: 6) {
                    Text("●").foregroundStyle(face.condition.isActive ? Wha.accent : Wha.muted)
                        .opacity(blink && face.condition.isActive ? 0.2 : 1)
                    Text(face.condition.title(now: now)).foregroundStyle(Wha.muted).accessibilityIdentifier("bandStatus")
                }
                .font(Wha.font(15))
            }
        }
        .onAppear {
            guard !reduceMotion, !store.isSample else { return }
            withAnimation(.easeInOut(duration: 0.8).repeatForever()) { blink = true }
        }
    }

    @ViewBuilder
    private func controls(_ face: BandFace) -> some View {
        if case .paused(let end) = face.condition {
            HStack(spacing: 10) {
                Button("Resume now") { BandControls.resume(bracelet, store) }.buttonStyle(WhaPrimaryStyle()).accessibilityIdentifier("resume")
                Button("+ 30 min") { BandControls.pause(bracelet, store, extending: end) }.buttonStyle(WhaOutlineStyle()).frame(width: 100)
                    .accessibilityIdentifier("extend")
            }
        } else if face.condition == .notPaired {
            Button("Pair your band") { store.path.append(.pairBand) }.buttonStyle(WhaPrimaryStyle())
        } else if !face.input.wantsRecording {
            Button("Resume recording") { bracelet.resumeByUser() }.buttonStyle(WhaPrimaryStyle()).accessibilityIdentifier("resumeRecording")
        } else {
            Button("Pause for 30 minutes") { BandControls.pause(bracelet, store, extending: nil) }
                .buttonStyle(WhaPrimaryStyle()).disabled(!face.input.connected || !face.input.wantsRecording)
                .accessibilityIdentifier("pause")
        }
    }

    private var menu: some View {
        VStack(spacing: 0) {
            line("Streak", .streak) { FlameIcon(count: streak) }
            WhaDivider()
            line("Recordings", .recordings) { Image(systemName: "waveform") }
            WhaDivider()
            line("Privacy", .privacy) { Image(systemName: "lock") }
            WhaDivider()
            line("Account", .account) { Image(systemName: "person") }
            WhaDivider()
            line("Subscription", .subscription) { Image(systemName: "creditcard") }
            WhaDivider()
            line("Help", .help) { Image(systemName: "questionmark.circle") }
        }
        .padding(.vertical, 4).whaCard()
    }

    private func line<Icon: View>(_ title: String, _ route: WhaRoute, @ViewBuilder icon: () -> Icon) -> some View {
        Button { store.path.append(route) } label: {
            HStack(spacing: 14) {
                icon().font(.system(size: 17)).foregroundStyle(Wha.accent).frame(width: 40, height: 40)
                    .background(Wha.tile, in: RoundedRectangle(cornerRadius: 12)).accessibilityHidden(true)
                Text(title).font(Wha.font(16))
                Spacer()
                Text("›").foregroundStyle(Wha.muted)
            }
            .padding(.horizontal, 18).frame(minHeight: 56).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityIdentifier("menu\(title)")
    }

    private func battery(_ face: BandFace) -> some View {
        HStack(spacing: 10) {
            Image(systemName: face.input.charging ? "battery.100percent.bolt" : "battery.75percent").foregroundStyle(Wha.accent)
            if let percent = face.percent {
                Text("\(percent)%").font(Wha.font(17, 600))
            } else {
                Text(face.input.charging ? "Charging" : "Battery unknown").font(Wha.font(14)).foregroundStyle(Wha.muted)
            }
        }
        .frame(maxWidth: .infinity).padding(.vertical, 12).background(Wha.black)
        .accessibilityElement(children: .combine).accessibilityIdentifier("batteryLine")
    }
}

/// The flame is solid: the hollow of the symbol is filled in.
struct SolidFlame: View {
    var size: CGFloat
    var body: some View {
        ZStack {
            Image(systemName: "flame.fill").font(.system(size: size))
            Ellipse().frame(width: size * 0.5, height: size * 0.55).offset(y: size * 0.2)
        }
        .foregroundStyle(Wha.flame)
    }
}

struct FlameIcon: View {
    var count: Int
    var body: some View {
        ZStack {
            Image(systemName: "flame.fill").font(.system(size: 24)).foregroundStyle(Wha.flame)
            // The symbol is hollow: fill it so that the figure can be read.
            if count > 0 { Ellipse().fill(Wha.flame).frame(width: 13, height: 14).offset(y: 4) }
            if count > 0 { Text("\(min(count, 999))").font(Wha.font(count > 99 ? 8 : 11, 700)).foregroundStyle(Wha.onAccent).offset(y: 4) }
        }
    }
}

/// Streak, conversations of the week, battery.
struct StreakView: View {
    @EnvironmentObject private var store: WhaStore
    @State private var history: [DayUsage]?
    @State private var todayCount: Int?
    @State private var failure: String?

    static func streak(_ history: [DayUsage], today: Date) -> Streak {
        let format = Streak.dayFormatter(paris)
        return Streak.of(active: Set(history.filter { $0.receivedSeconds > 0 || $0.funnel.listened > 0 }.map { format.string(from: $0.date) }),
                         today: today, zone: paris)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            WhaBack(title: store.bandTitle) { store.path.removeLast() }.padding(.horizontal, 22)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let history {
                        headline(history)
                        chart(history)
                        figures(history)
                    } else if let failure {
                        Text(failure).font(Wha.font(15)).foregroundStyle(Wha.flame)
                        Button("Try again") { Task { await load() } }.buttonStyle(WhaOutlineStyle())
                    } else {
                        ProgressView().tint(Wha.accent).frame(maxWidth: .infinity).padding(.top, 60)
                    }
                }
                .padding(.horizontal, 22).padding(.top, 16).padding(.bottom, 20)
            }
        }
        .padding(.top, 4)
        .whaScreen()
        .task { await load() }
    }

    private func load() async {
        failure = nil
        do {
            let value = try await store.source.history()
            let report = await store.source.report(on: store.source.today)
            todayCount = report.failure == nil ? report.conversations.count : nil
            history = value
        } catch {
            failure = store.online ? "Your history couldn’t be loaded." : "You are offline."
        }
    }

    private func usage(_ history: [DayUsage], _ key: String) -> DayUsage? {
        let format = Streak.dayFormatter(paris)
        return history.first { format.string(from: $0.date) == key }
    }

    private func headline(_ history: [DayUsage]) -> some View {
        let streak = Self.streak(history, today: store.source.today)
        let format = Streak.dayFormatter(paris)
        let todayKey = format.string(from: store.source.today)
        return VStack(alignment: .leading, spacing: 4) {
            Text("\(streak.current)").font(Wha.font(96, 500, relativeTo: .largeTitle)).tracking(-4).accessibilityIdentifier("streak")
            Text("day streak").font(Wha.font(21, 600))
            Text("Best: \(streak.best) \(streak.best == 1 ? "day" : "days")").font(Wha.font(14)).foregroundStyle(Wha.muted)
            HStack {
                ForEach(Streak.week(of: store.source.today, zone: paris), id: \.key) { day in
                    let on = usage(history, day.key).map { $0.receivedSeconds > 0 || $0.funnel.listened > 0 } ?? false
                    VStack(spacing: 14) {
                        Text(WhaText.shortWeekday(day.date, zone: paris)).font(Wha.font(13, day.key == todayKey ? 600 : 400))
                            .foregroundStyle(day.key == todayKey ? Wha.text : Wha.muted)
                        Group {
                            if on { SolidFlame(size: 22) }
                            else { Circle().strokeBorder(Wha.line, lineWidth: 2) }
                        }
                        .frame(width: 32, height: 32)
                    }
                    .frame(maxWidth: .infinity)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(WhaText.spokenDay(day.date, zone: paris)): \(on ? "listened" : "nothing")")
                }
            }
            .padding(.top, 26)
        }
    }

    private func chart(_ history: [DayUsage]) -> some View {
        let week = Streak.week(of: store.source.today, zone: paris)
        let values = week.map { usage(history, $0.key)?.speechSeconds ?? 0 }
        let axis = Double(Streak.axisHours(maxSeconds: values.max() ?? 0))
        let todayKey = Streak.dayFormatter(paris).string(from: store.source.today)
        let today = usage(history, todayKey)?.speechSeconds ?? 0
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Conversations").font(Wha.font(15))
                Spacer()
                Text((todayCount.map { "\($0) today · " } ?? "Today · ") + WhaText.span(today)).font(Wha.font(13)).foregroundStyle(Wha.muted)
            }
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading) {
                    Text("\(Int(axis)) h"); Spacer(); Text(String(format: "%g h", axis / 2)); Spacer(); Text("0")
                }
                .font(Wha.font(11)).foregroundStyle(Wha.muted).frame(width: 30, height: 74, alignment: .leading)
                ForEach(Array(week.enumerated()), id: \.offset) { index, day in
                    VStack(spacing: 8) {
                        VStack { Spacer(minLength: 0)
                            RoundedRectangle(cornerRadius: 5).fill(day.key == todayKey ? Wha.accent : Wha.bar)
                                .frame(height: max(CGFloat(values[index] / (axis * 3600)) * 68, values[index] > 0 ? 4 : 2))
                                .opacity(values[index] > 0 ? 1 : 0.3)
                        }
                        .frame(height: 74)
                        Text(WhaText.shortWeekday(day.date, zone: paris)).font(Wha.font(11, day.key == todayKey ? 600 : 400))
                            .foregroundStyle(day.key == todayKey ? Wha.text : Wha.muted)
                    }
                    .frame(maxWidth: .infinity)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(WhaText.spokenDay(day.date, zone: paris)): \(WhaText.span(values[index])) of conversation")
                }
            }
        }
        .padding(18).whaCard()
    }

    private func figures(_ history: [DayUsage]) -> some View {
        let todayKey = Streak.dayFormatter(paris).string(from: store.source.today)
        let listened = usage(history, todayKey)?.funnel.listened ?? 0
        return WithBandFace { face, _ in
            VStack(spacing: 0) {
                figure("Battery", face.input.charging ? "Charging" : "Charge level", face.percent.map { "\($0)%" } ?? "—")
                WhaDivider(inset: 20)
                figure("Band on", "Worn and listening", WhaText.worn(listened))
                WhaDivider(inset: 20)
                figure("Conversations", "Heard and kept today", todayCount.map(String.init) ?? "—")
            }
            .padding(.vertical, 4).whaCard()
        }
    }

    private func figure(_ title: String, _ caption: String, _ value: String) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(Wha.font(16))
                Text(caption).font(Wha.font(13)).foregroundStyle(Wha.muted)
            }
            Spacer()
            Text(value).font(Wha.font(16, 600))
        }
        .padding(.horizontal, 20).frame(minHeight: 61)
        .accessibilityElement(children: .combine)
    }
}
