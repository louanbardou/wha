import BraceletCore
import Charts
import SwiftUI

enum SoundScale {
    static let range = 20.0 ... 105.0
    /// dBFS measured on the chip -> approximate, uncalibrated dB.
    static func decibels(_ dbfs: Double) -> Double { dbfs + SoundLevel.approximateOffset }
    static func fraction(_ dbfs: Double) -> CGFloat {
        let value = min(max(decibels(dbfs), range.lowerBound), range.upperBound)
        return CGFloat((value - range.lowerBound) / (range.upperBound - range.lowerBound))
    }
}

/// State, level, bar and threshold (orange line).
struct SoundMeter: View {
    let sample: SoundSample
    let gating: Bool
    var compact = false
    @EnvironmentObject private var musicFilter: MusicFilter

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 8 : 12) {
            let music = musicFilter.deletingNow
            Text(music ? "Music playing · not sending"
                 : !gating ? "Sending everything" : sample.open ? "Sending sound" : "Silence · not sending")
                .textStyle(compact ? 16 : 18, .bold, !music && (sample.open || !gating) ? Theme.green : Theme.textMuted)
            Text("\(Int(SoundScale.decibels(sample.sound.level))) dB").textStyle(compact ? 30 : 44, .bold)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.track)
                    Capsule().fill(sample.open ? Theme.green : Theme.accent)
                        .frame(width: g.size.width * SoundScale.fraction(sample.sound.level))
                    Rectangle().fill(Theme.orange).frame(width: 3, height: 30)
                        .offset(x: g.size.width * SoundScale.fraction(sample.sound.threshold))
                }
                .frame(height: 16)
                .frame(maxHeight: .infinity)
            }
            .frame(height: 34)
            .animation(.easeOut(duration: 0.25), value: sample.sound.level)
            Text("8 s average \(Int(SoundScale.decibels(sample.sound.floor))) dB · threshold \(Int(SoundScale.decibels(sample.sound.threshold))) dB (approximate)")
                .textStyle(13, .regular, Theme.textMuted)
        }
    }
}

struct SoundMeterCard: View {
    let sample: SoundSample
    let gating: Bool

    var body: some View {
        SoundMeter(sample: sample, gating: gating)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .card()
    }
}

/// Level (blue) and threshold (orange) of the last seconds.
struct SoundHistoryChart: View {
    let samples: [SoundSample]

    var body: some View {
        Chart {
            ForEach(samples) { s in
                LineMark(x: .value("Time", s.time), y: .value("dB", SoundScale.decibels(s.sound.level)), series: .value("Curve", "level"))
                    .foregroundStyle(Theme.accent)
                LineMark(x: .value("Time", s.time), y: .value("dB", SoundScale.decibels(s.sound.threshold)), series: .value("Curve", "threshold"))
                    .foregroundStyle(Theme.orange)
            }
        }
        .chartYScale(domain: SoundScale.range)
        .chartXAxis(.hidden)
        .accessibilityLabel("Recent sound level and threshold")
    }
}

/// At the top of Settings: the live essentials, and "See more" leading to the Sound level page.
struct SoundSummaryCard: View {
    @EnvironmentObject private var bracelet: BraceletManager
    @EnvironmentObject private var musicFilter: MusicFilter
    let seeMore: () -> Void

    /// Without a live measurement, the line only makes sense if a recording is requested.
    private var musicWithoutLevel: Bool {
        #if DEBUG
        if DebugOptions.sampleData { return musicFilter.deletingNow }
        #endif
        return musicFilter.deletingNow && bracelet.intent == .recording
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let hold = bracelet.micHold {
                Text(hold.text).textStyle(16, .bold)
            } else if let last = bracelet.soundHistory.last, bracelet.boardRecording {
                SoundMeter(sample: last, gating: bracelet.boardGating, compact: true)
                SoundHistoryChart(samples: bracelet.soundHistory).frame(height: 90)
            } else {
                Text(musicWithoutLevel ? "Music playing · not sending" : "Sound level")
                    .textStyle(16, .bold, musicWithoutLevel ? Theme.textMuted : Theme.text)
                Text("The live level appears while the band is connected and recording.")
                    .textStyle(14, .regular, Theme.textSoft)
            }
            Button(action: seeMore) {
                Text("See more ›")
                    .textStyle(15, .bold, Theme.accent)
                    .frame(maxWidth: .infinity, minHeight: 40, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(16)
        .card()
    }
}

/// Asks the band for measurements only while this screen is visible and the app is in the foreground.
private struct LiveSound: ViewModifier {
    @EnvironmentObject private var bracelet: BraceletManager
    @Environment(\.scenePhase) private var scenePhase
    let viewer: String
    @State private var visible = false

    func body(content: Content) -> some View {
        content
            .onAppear {
                visible = true
                bracelet.setViewingLevel(scenePhase == .active, by: viewer)
            }
            .onDisappear {
                visible = false
                bracelet.setViewingLevel(false, by: viewer)
            }
            .onChange(of: scenePhase) { _, phase in bracelet.setViewingLevel(visible && phase == .active, by: viewer) }
    }
}

extension View {
    func showsLiveSound(as viewer: String) -> some View { modifier(LiveSound(viewer: viewer)) }
}
