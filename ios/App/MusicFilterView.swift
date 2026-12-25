import BraceletCore
import SwiftUI

struct MusicFilterView: View {
    @EnvironmentObject private var filter: MusicFilter

    private var live: MusicCut.Conditions? { filter.live }

    var body: some View {
        Form {
            Section {
                Toggle("Delete audio during speaker music", isOn: $filter.enabled)
            } footer: {
                Text("While another app plays sound on this iPhone without headphones, or Spotify plays on a speaker, the band audio is deleted on this iPhone and never uploaded. This includes anything said over the sound, and it can’t be undone.")
            }
            Section {
                HStack {
                    Image(systemName: filter.deletingNow ? "trash.fill" : "checkmark.shield.fill")
                        .foregroundStyle(filter.deletingNow ? Theme.textSoft : Color.green)
                        .accessibilityHidden(true)
                    Text(filter.deletingNow ? "Right now: audio is deleted" : "Right now: audio is kept").bold()
                }
                LabeledContent("Other audio on this iPhone", value: filter.phonePlaying ?? "None, or on headphones")
            }
            Section {
                condition(1, "Filter switched on", met: filter.enabled, detail: filter.enabled ? "On" : "Off")
                condition(2, "Spotify is playing", met: live?.playing, detail: playingDetail)
                condition(3, "It plays on a speaker", met: live.map { $0.playing == true && $0.onSpeaker }, detail: speakerDetail)
            } header: {
                Text("Spotify on a speaker: all 3 met")
            } footer: {
                Text("On this iPhone, every output counts as a speaker, its own included, except wired headphones, AirPods (recognised by their name) and devices you marked as headphones. Any other Spotify device counts as a speaker, including a computer.\n\nAlways kept: pauses (and 1 s at each edge of the sound), moments the iPhone could not check, and audio recorded before the filter was switched on.")
            }
            Section("This iPhone’s audio output") {
                LabeledContent(filter.current.name.isEmpty ? "None" : filter.current.name, value: label(filter.current.kind))
            }
            if !filter.bluetoothDevices.isEmpty {
                Section {
                    ForEach(filter.bluetoothDevices, id: \.self) { device in
                        // AirPods are always earphones.
                        if device.lowercased().contains("airpods") {
                            LabeledContent(device, value: "Headphones")
                        } else {
                            Picker(device, selection: Binding(get: { filter.marks[device] ?? .speaker },
                                                              set: { filter.mark(device, $0) })) {
                                Text("Speaker").tag(AudioOutput.Mark.speaker)
                                Text("Headphones").tag(AudioOutput.Mark.headphones)
                            }
                        }
                    }
                } header: {
                    Text("Bluetooth devices")
                } footer: {
                    Text("Every Bluetooth device counts as a speaker except AirPods. If one of these is a pair of headphones, mark it so.")
                }
            }
            Section {
                if filter.removals.entries.isEmpty {
                    Text("Nothing deleted yet.").foregroundStyle(.secondary)
                }
                ForEach(filter.removals.entries) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        LabeledContent(Date(timeIntervalSince1970: Double(entry.atMs) / 1000)
                            .formatted(date: .abbreviated, time: .shortened), value: formatDuration(entry.seconds))
                        Text(entry.cause).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text(filter.removals.entries.isEmpty ? "Deleted audio"
                     : "Deleted audio · \(formatDuration(filter.removals.totalSeconds)) in total")
            }
        }
        .navigationTitle("Speaker music filter")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .onAppear { filter.sample(force: true) }
    }

    private var playingDetail: String {
        switch live?.playing {
        case true?: return "Playing"
        case false?: return "Not playing, or on AirPods"
        default: return "Unknown"
        }
    }

    private var speakerDetail: String {
        guard let live, live.playing == true else { return "No music to check" }
        let device = live.device ?? "Unknown device"
        if device.lowercased() == "smartphone" { return "iPhone → \(label(filter.current.kind))" }
        return "Spotify device: \(device)"
    }

    /// `met` nil: unknown.
    private func condition(_ number: Int, _ title: String, met: Bool?, detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: met == true ? "checkmark.circle.fill" : met == false ? "xmark.circle" : "questionmark.circle")
                .foregroundStyle(met == true ? Theme.red : Color.secondary)
                .accessibilityLabel(met == true ? "Met" : met == false ? "Not met" : "Unknown")
            VStack(alignment: .leading, spacing: 2) {
                Text("\(number). \(title)")
                Text(detail).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func label(_ kind: AudioOutput) -> String {
        switch kind {
        case .externalSpeaker: return "Speaker"
        case .headphones: return "Headphones"
        case .phoneSpeaker: return "iPhone speaker"
        case .unknown: return "Unrecognised"
        }
    }
}
