import BraceletCore
import SwiftUI

/// Settings > Synchronization: current problems and latest successes.
struct HealthView: View {
    @ObservedObject private var health = HealthMonitor.shared

    var body: some View {
        List {
            if !health.problems.isEmpty {
                Section("Problems") {
                    ForEach(health.problems) { problem in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(problem.message)
                            if let since = problem.since {
                                Text("Since \(when(since))").font(.footnote).foregroundStyle(Theme.textMuted)
                            }
                        }
                    }
                }
                .listRowBackground(Theme.card)
            }
            Section("Latest successes") {
                row("Mac export", health.state.report?.lastExport)
                row("Audio received", health.state.report?.lastSegment)
                row("Transcription", health.state.report?.lastTranscription)
                row("Summaries started", health.state.report?.lastOverview)
            }
            .listRowBackground(Theme.card)
            if let sources = health.state.report?.sources, !sources.isEmpty {
                Section {
                    ForEach(sources.keys.sorted(), id: \.self) { name in
                        row(name.replacingOccurrences(of: "_", with: " "), sources[name])
                    }
                } header: {
                    Text("Last data seen by the Mac")
                } footer: {
                    Text("For information: a source with nothing new is not an error.")
                }
                .listRowBackground(Theme.card)
            }
            Section {
                row("Last server check", health.state.report?.checkedAt)
            } footer: {
                Text("No alert is sent: this state is only shown here.")
            }
            .listRowBackground(Theme.card)
        }
        .darkList(title: "Synchronization")
        .refreshable { await health.refresh() }
        .task { await health.refresh() }
    }

    private func row(_ label: String, _ date: Date?) -> some View {
        LabeledContent(label, value: date.map(when) ?? "—")
    }

    private func when(_ date: Date) -> String {
        Calendar.current.isDateInToday(date) ? Formats.time.string(from: date)
            : "\(Formats.day.string(from: date)) · \(Formats.time.string(from: date))"
    }
}
