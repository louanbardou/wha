import BraceletCore
import SwiftUI

/// Battery cycles: average battery life, current cycle and past cycles (most recent on top).
struct BatteryView: View {
    @EnvironmentObject private var bracelet: BraceletManager

    private var log: BatteryLog {
        #if DEBUG
        if DebugOptions.sampleData { return Self.sample }
        #endif
        return bracelet.batteryLog
    }

    var body: some View {
        ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    averageCard
                    if let current = log.current {
                        heading("Current cycle")
                        cycleCard(current, remaining: log.remaining)
                    }
                    heading("Past cycles")
                    if log.past.isEmpty {
                        EmptyStateCard(title: "No past cycle yet",
                                       detail: "A cycle runs from unplugging the band to its next charge. History is kept from now on.")
                    } else {
                        ForEach(log.past.reversed()) { cycleCard($0) }
                    }
                    Text("The level is estimated from the voltage, so every figure here is approximate. Levels are only known while the band is connected to this iPhone.")
                        .textStyle(12.5, .regular, Theme.textMuted)
                }
                .padding(Theme.margin)
        }
        .darkList(title: "Battery")
    }

    private var averageCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Average battery life").textStyle(13, .regular, Theme.textMuted)
            Text(log.fullChargeDuration.map { "≈ " + Self.length($0) } ?? "—").textStyle(34, .bold)
            Text(log.measuredCount == 0
                 ? "Needs one cycle of at least 1 h that uses 20% or more."
                 : "Full charge to empty, from \(log.measuredCount) cycle\(log.measuredCount == 1 ? "" : "s").")
                .textStyle(13, .regular, Theme.textSoft)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .card()
    }

    private func heading(_ text: String) -> some View {
        Text(text).textStyle(16, .bold).padding(.top, 5).accessibilityAddTraits(.isHeader)
    }

    private func cycleCard(_ cycle: BatteryCycle, remaining: TimeInterval? = nil) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(Self.length(cycle.duration)).textStyle(19, .bold)
                Spacer()
                Text("\(cycle.startPercent)% → \(cycle.endPercent)%").textStyle(15, .regular, Theme.textSoft)
            }
            Text("\(Formats.day.string(from: cycle.start)) \(Formats.time.string(from: cycle.start)) → \(Formats.day.string(from: cycle.end)) \(Formats.time.string(from: cycle.end))")
                .textStyle(13, .regular, Theme.textMuted)
            if let remaining {
                Text("About \(Self.length(remaining)) left").textStyle(14, .regular, Theme.accent)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .card()
        .accessibilityElement(children: .combine)
    }

    static func length(_ seconds: TimeInterval) -> String {
        let minutes = Int(seconds / 60)
        if minutes >= 48 * 60 { return "\(minutes / 1440) d \(minutes % 1440 / 60) h" }
        return minutes >= 60 ? "\(minutes / 60) h \(String(format: "%02d", minutes % 60))" : "\(minutes) min"
    }

    #if DEBUG
    private static var sample: BatteryLog {
        var log = BatteryLog()
        let now = Date()
        for (start, hours, from, to) in [(100.0, 21.0, 100, 12), (60.0, 17.0, 98, 25), (7.0, 6.0, 100, 71)] {
            log.record(percent: from, at: now.addingTimeInterval(-start * 3600))
            log.record(percent: to, at: now.addingTimeInterval((hours - start) * 3600))
            if start > 10 { log.close() }
        }
        return log
    }
    #endif
}
