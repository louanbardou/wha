import BraceletCore
import SwiftUI

/// Settings > Diagnostics: upload state and session quality figures.
struct DiagnosticsView: View {
    @EnvironmentObject private var bracelet: BraceletManager

    var body: some View {
        let s = bracelet.stats
        List {
            UsageSection()
            Section("Radio link in use") {
                Text(bracelet.radioSettings ?? "not read yet (connect the band)")
                    .font(.footnote)
                    .task {
                        // The phone can change these settings a few seconds after connecting.
                        while !Task.isCancelled {
                            bracelet.refreshRadioSettings()
                            try? await Task.sleep(for: .seconds(5))
                        }
                    }
            }
            .listRowBackground(Theme.card)
            ServerSection()
            Section("Session quality") {
                LabeledContent("Audio received", value: frames(s.framesSaved))
                LabeledContent("Still on the band", value: frames(bracelet.boardBacklog))
                LabeledContent("Receive speed", value: String(format: "%.1f × real time", bracelet.speed))
                LabeledContent("Best catch-up",
                               value: bracelet.bestCatchUp > 0 ? String(format: "%.1f × real time", bracelet.bestCatchUp) : "not measured yet")
                LabeledContent("Packet size (MTU)", value: "\(bracelet.mtu)")
                LabeledContent("Discarded after Stop", value: frames(s.discardedAfterStop))
                LabeledContent("Silence skipped", value: frames(s.skippedSilenceFrames))
                LabeledContent("Microphone off", value: frames(s.micOffFrames))
                LabeledContent("Sound gate now", value: bracelet.boardState?.micOff == true ? "microphone off" : !bracelet.boardGating ? "off (sends everything)" : bracelet.gateOpen ? "open" : "closed (silence)")
                LabeledContent("Lost frames", value: "\(s.missingFrames)")
                LabeledContent("Dropped on the board", value: "\(s.boardDropped)")
                LabeledContent("Invalid packets", value: "\(s.malformed)")
                LabeledContent("Bluetooth disconnections", value: "\(bracelet.disconnections)")
                LabeledContent("Slowest compression",
                               value: String(format: "%.1f ms / 19.8", Double(s.maxEncodeMicroseconds) / 1000))
            }
            .listRowBackground(Theme.card)
        }
        .darkList(title: "Diagnostics")
    }

    private func frames<N: BinaryInteger>(_ count: N) -> String {
        formatDuration(Double(count) * BraceletProtocol.frameDurationSeconds)
    }
}

struct ServerSection: View {
    @EnvironmentObject private var uploader: Uploader

    var body: some View {
        Section("wha. server") {
            LabeledContent("Files waiting to upload", value: "\(uploader.pending)")
            LabeledContent("Last confirmation",
                           value: uploader.lastSuccess.map { Formats.dateTime.string(from: $0) } ?? "none since launch")
            if let error = uploader.lastError {
                Label(error, systemImage: "exclamationmark.icloud")
                    .foregroundStyle(Theme.textSoft)
            }
            Button("Upload now") { uploader.sweep() }
        }
        .listRowBackground(Theme.card)
    }
}
