import BraceletCore
import Charts
import SwiftUI

/// Live sound level and adaptive threshold computed on the chip.
struct SoundLevelView: View {
    @EnvironmentObject private var bracelet: BraceletManager
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let hold = bracelet.micHold {
                    Text(hold.text).textStyle(16, .bold)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                        .card()
                } else if let last = bracelet.soundHistory.last, bracelet.boardRecording {
                    SoundMeterCard(sample: last, gating: bracelet.boardGating)
                } else {
                    EmptyStateCard(title: "No live level yet",
                                   detail: "Connect the band and start recording. Levels are measured on the band while its microphone is on.")
                }
                sensitivity
                if !bracelet.soundHistory.isEmpty, bracelet.boardRecording, bracelet.micHold == nil {
                    SoundHistoryChart(samples: bracelet.soundHistory)
                        .frame(height: 180)
                        .padding(14)
                        .card()
                }
                Text("The marker is the threshold: it follows the surrounding noise. Audio is sent while the sound goes above it, plus about 1 s before and 4 s after, once the sound has lasted long enough (so sending starts with a short delay). Values are sent only while this screen or Settings is visible, inside messages the band already sends: about once a second in silence. This adds a few bytes of radio, no extra messages.")
                    .textStyle(13, .regular, Theme.textMuted)
            }
            .padding(Theme.margin)
        }
        .darkList(title: "Sound level")
        .showsLiveSound(as: "sound level")
    }

    private var sensitivity: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(get: { bracelet.useFixedThreshold },
                                 set: { bracelet.useFixedThreshold = $0; bracelet.sendSensitivity() })) {
                Text("Also require a minimum level").textStyle(16, .bold)
            }
            if bracelet.useFixedThreshold {
                Text("Minimum level: \(bracelet.fixedDecibels) dB").textStyle(16, .bold)
                Slider(value: Binding(get: { Double(bracelet.fixedDecibels) },
                                      set: { bracelet.fixedDecibels = Int($0.rounded()) }),
                       in: 20...80, step: 1) { editing in
                    if !editing { bracelet.sendSensitivity() }
                }
                .accessibilityValue("\(bracelet.fixedDecibels) decibels")
                HStack {
                    Text("20 dB")
                    Spacer()
                    Text("80 dB")
                }
                .textStyle(12.5, .regular, Theme.textMuted)
                Text("Added to the margin below: a sound must clear BOTH. The orange line shows the higher of the two. Set low, it changes nothing; set high, quiet speech is lost.")
                    .textStyle(12.5, .regular, Theme.textMuted)
            }
            Theme.line.frame(height: 1).padding(.vertical, 6)
            VStack(alignment: .leading, spacing: 8) {
            Text("Threshold: \(bracelet.gateMargin) dB above the 8 s average").textStyle(16, .bold)
            Slider(value: Binding(get: { Double(bracelet.gateMargin) },
                                  set: { bracelet.gateMargin = Int($0.rounded()) }),
                   in: 1...40, step: 1) { editing in
                if !editing { bracelet.sendSensitivity() }
            }
            .accessibilityValue("\(bracelet.gateMargin) decibels")
            HStack {
                Text("More sensitive")
                Spacer()
                Text("Less sensitive")
            }
            .textStyle(12.5, .regular, Theme.textMuted)
            HStack {
                Text("Left: keeps quiet voices, sends more noise. Right: sends less, may miss quiet voices (lost for good). Default 5. The reference is the average of the quiet level of each of the last 8 s, so your own voice barely raises it.")
                    .textStyle(12.5, .regular, Theme.textMuted)
                Spacer()
                if bracelet.gateMargin != 5 {
                    Button("Reset") { bracelet.gateMargin = 5; bracelet.sendSensitivity() }
                }
            }
            }
            Theme.line.frame(height: 1).padding(.vertical, 6)
            Text(bracelet.minimumTenths == 0 ? "Minimum sound duration: none"
                 : String(format: "Minimum sound duration: %.1f s", Double(bracelet.minimumTenths) / 10))
                .textStyle(16, .bold)
            Slider(value: Binding(get: { Double(bracelet.minimumTenths) },
                                  set: { bracelet.minimumTenths = Int($0.rounded()) }),
                   in: 0...60, step: 5) { editing in
                if !editing { bracelet.sendSensitivity() }
            }
            .accessibilityValue(String(format: "%.1f seconds", Double(bracelet.minimumTenths) / 10))
            HStack {
                Text("0 s · send everything")
                Spacer()
                Text("6 s")
            }
            .textStyle(12.5, .regular, Theme.textMuted)
            Text("Applies when you release the slider. The longer it is, the later sending starts (the beginning is kept). Clicks and knocks are dropped. A single short answer after a silence is dropped too; during a conversation it is kept. The start of a long enough sound is not cut.")
                .textStyle(12.5, .regular, Theme.textMuted)
        }
        .padding(16)
        .card()
    }
}
