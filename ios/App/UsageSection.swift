import SwiftUI

/// Diagnostics: today's funnel. The detail is in Settings > Efficiency.
struct UsageSection: View {
    @Environment(\.conversationSource) private var source
    @State private var report: DayReport?

    var body: some View {
        Section {
            if let failure = report?.failure {
                Text(failure).foregroundStyle(.secondary)
            } else if let report {
                FunnelRow(title: "Today", funnel: report.hours.reduce(Funnel()) { $0 + $1.funnel },
                          unlogged: report.hours.reduce(0) { $0 + $1.receivedSeconds })
                    .listRowInsets(EdgeInsets())
            } else {
                ProgressView()
            }
        } footer: {
            Text("Hour by hour and day by day: Settings > Efficiency.")
        }
        .listRowBackground(Theme.card)
        .task {
            while !Task.isCancelled {
                let fresh = await source.report(on: Date())
                if !Task.isCancelled, fresh.failure == nil || report == nil { report = fresh }
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }
}
