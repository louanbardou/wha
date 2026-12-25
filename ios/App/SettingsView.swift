import BraceletCore
import SwiftUI

enum SettingsRoute: String, Hashable {
    case bracelet, recordings, diagnostics, preferences, level, usage, battery, health, musicFilter, info
}

struct SettingsView: View {
    @EnvironmentObject private var bracelet: BraceletManager
    @EnvironmentObject private var uploader: Uploader
    @State private var route: SettingsRoute? = SettingsView.initialRoute

    private static var initialRoute: SettingsRoute? {
        #if DEBUG
        if let name = DebugOptions.value(after: "-openScreen") { return SettingsRoute(rawValue: name) }
        #endif
        return nil
    }

    private var status: BraceletStatus { .current(bracelet, uploader) }

    var body: some View {
        VStack(spacing: 0) {
            ScreenHeader(title: "Advanced")
            ScrollView {
                VStack(spacing: 0) {
                    SoundSummaryCard { route = .level }
                        .padding(.bottom, 16)
                    Button { route = .battery } label: { BatteryCard(status: status) }
                        .buttonStyle(.plain)
                        .accessibilityHint("Opens battery history")
                    mainButton.padding(.top, 16)
                    Text("While charging, recording turns off automatically.")
                        .textStyle(13, .regular, Theme.textMuted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 4)
                        .padding(.top, 17)
                    below
                }
                .padding(.horizontal, Theme.margin)
                .padding(.top, 14)
                .padding(.bottom, 24)
            }
        }
        .background(Theme.background)
        .showsLiveSound(as: "settings")
        .toolbar(.hidden, for: .navigationBar)
        .navigationDestination(item: $route) { route in
            switch route {
            case .bracelet: BraceletView()
            case .recordings: RecordingsView()
            case .diagnostics: DiagnosticsView()
            case .preferences: PreferencesView()
            case .level: SoundLevelView()
            case .usage: UsageHistoryView()
            case .battery: BatteryView()
            case .health: HealthView()
            case .musicFilter: MusicFilterView()
            case .info: SettingsInfoView()
            }
        }
    }

    // MARK: Main button

    /// Sample data is for looking only: its buttons never reach the manager.
    private func act(_ action: () -> Void) {
        if !status.isSample { action() }
    }

    @ViewBuilder private var mainButton: some View {
        if !status.paired {
            Button("Connect a band") { route = .bracelet }
                .buttonStyle(CapsuleButtonStyle(fill: Theme.blue))
        }
    }

    private var rowDivider: some View {
        Theme.rowDivider.frame(height: 1).padding(.horizontal, 16)
    }

    // MARK: Everything the mockup does not show

    private var below: some View {
        VStack(spacing: 12) {
            if let message = bracelet.message, !status.isSample {
                notice(message, action: "Dismiss") { bracelet.message = nil }
            }
            if let problem = status.connectionProblem {
                notice(problem)
            }
            if status.intent != .recording && status.paired && !status.ready {
                footnote("Out of range, Stop reaches the band only when it reconnects. Anything it captured after you tapped is discarded.")
            }
            if !status.isSample {
                // About five seconds of audio or more still waiting on the bracelet.
                if bracelet.boardBacklog > 250 {
                    notice("Still on the band: \(formatDuration(Double(bracelet.boardBacklog) * BraceletProtocol.frameDurationSeconds)) of audio.",
                           color: Theme.textSoft, icon: "arrow.down.circle")
                }
                if bracelet.boardFull {
                    notice("The band’s memory is full: the oldest sound is replaced.")
                }
                if let error = uploader.lastError {
                    notice(error, icon: "exclamationmark.icloud", action: "Retry upload") {
                        uploader.sweep()
                    }
                }
            }
            links
        }
        .padding(.top, 20)
    }

    private typealias MenuItem = (title: String, icon: String, route: SettingsRoute)

    /// Most consulted first, then by category.
    private static let menu: [(category: String, items: [MenuItem])] = [
        ("Monitoring", [
            ("Battery", "battery.75percent", .battery),
            ("Sound level", "waveform", .level),
            ("Diagnostics", "stethoscope", .diagnostics),
            ("Efficiency", "chart.bar.fill", .usage),
        ]),
        ("Recording", [
            ("Speaker music filter", "music.note", .musicFilter),
            ("Recordings on this iPhone", "folder.fill", .recordings),
            ("Synchronization", "arrow.triangle.2.circlepath", .health),
        ]),
        ("Band & app", [
            ("Band", "applewatch", .bracelet),
            ("Preferences & privacy", "gearshape.fill", .preferences),
            ("Info", "info.circle", .info),
        ]),
    ]

    private var links: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Self.menu, id: \.category) { group in
                Text(group.category)
                    .textStyle(13, .bold, Theme.textMuted)
                    .padding(.horizontal, 4)
                    .padding(.top, group.category == Self.menu.first?.category ? 0 : 12)
                    .accessibilityAddTraits(.isHeader)
                VStack(spacing: 0) {
                    ForEach(group.items, id: \.route) { item in
                        if item.route != group.items.first?.route { rowDivider }
                        link(item.title, item.icon, item.route)
                    }
                }
                .card()
            }
        }
        .padding(.top, 4)
    }

    private func link(_ title: String, _ icon: String, _ destination: SettingsRoute) -> some View {
        Button { route = destination } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 16))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 24)
                    .accessibilityHidden(true)
                Text(title).textStyle(16)
                Spacer()
                Text("›").textStyle(19, .regular, Theme.textMuted).accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func footnote(_ text: String) -> some View {
        Text(text)
            .textStyle(13, .regular, Theme.textMuted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
    }

    private func notice(_ text: String, color: Color = Theme.orange, icon: String = "exclamationmark.triangle",
                        action: String? = nil, perform: @escaping () -> Void = {}) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).foregroundStyle(color).padding(.top, 2).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                Text(text).textStyle(14, .regular, Theme.textSoft)
                if let action {
                    Button(action, action: perform).textStyle(14, .bold, Theme.accent)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .card(radius: 16)
    }
}

/// A large battery, green then orange then red; a tap opens the battery history.
private struct BatteryCard: View {
    let status: BraceletStatus

    var body: some View {
        HStack(spacing: 12) {
            gauge
            if status.charging { Image(systemName: "bolt.fill").font(.system(size: 15)).foregroundStyle(Theme.textMuted) }
            Text(status.batteryValue).textStyle(22, .bold).monospacedDigit()
            Text("›").textStyle(19, .regular, Theme.textMuted)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 64)
        .card()
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(status.connectionTitle)
        .accessibilityValue(status.batteryPercent.map { "Battery \($0) percent. \(status.batteryDescription)" }
                            ?? status.batteryDescription)
    }

    /// Without a known level, the empty battery says why (band not connected, searching…).
    private var gauge: some View {
        HStack(spacing: 3) {
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 10).stroke(Theme.textMuted, lineWidth: 2)
                    if let percent = status.batteryPercent {
                        if percent > 0 {
                            RoundedRectangle(cornerRadius: 6).fill(status.batteryColor)
                                .frame(width: max(10, (geometry.size.width - 8) * CGFloat(min(percent, 100)) / 100))
                                .padding(4)
                        }
                    } else {
                        Text(status.connectionTitle)
                            .textStyle(13, .regular, Theme.textMuted)
                            .lineLimit(1).minimumScaleFactor(0.7)
                            .padding(.horizontal, 10)
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .frame(height: 32)
            RoundedRectangle(cornerRadius: 2).fill(Theme.textMuted).frame(width: 4, height: 12)
        }
    }
}

/// Settings > Info: the technical state, off the main page.
private struct SettingsInfoView: View {
    @EnvironmentObject private var bracelet: BraceletManager
    @EnvironmentObject private var uploader: Uploader

    private var status: BraceletStatus { .current(bracelet, uploader) }

    var body: some View {
        ScrollView {
            statusRows
                .padding(.horizontal, Theme.margin)
                .padding(.vertical, 16)
        }
        .background(Theme.background)
        .navigationTitle("Info")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
    }

    // MARK: Rows

    private var statusRows: some View {
        VStack(spacing: 0) {
            InfoRow(label: "Status", value: status.statusText)
            rowDivider
            InfoRow(label: "Last sync", value: lastSync)
            rowDivider
            InfoRow(label: "Waiting to upload", value: "\(status.pending) chunk\(status.pending == 1 ? "" : "s")")
            rowDivider
            InfoRow(label: "Server", value: "wha.")
        }
        .card()
    }

    private var rowDivider: some View {
        Theme.rowDivider.frame(height: 1).padding(.horizontal, 16)
    }

    /// The uploader only knows about confirmations received since the app was launched.
    private var lastSync: String {
        guard let date = status.lastSync else { return "None since launch" }
        let time = Formats.time.string(from: date)
        if status.isSample || Calendar.current.isDateInToday(date) { return time }
        return "\(Formats.day.string(from: date)) · \(time)"
    }

}

private struct InfoRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(spacing: 12) {
            Text(label).textStyle(16).layoutPriority(1)
            Spacer(minLength: 0)
            Text(value)
                .textStyle(16, .regular, Theme.textMuted)
                .multilineTextAlignment(.trailing)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(minHeight: 51.5)
        .accessibilityElement(children: .combine)
    }
}
