import AVFoundation
import BraceletCore
import SwiftUI

/// Settings > Recordings on this iPhone.
struct RecordingsView: View {
    @EnvironmentObject private var bracelet: BraceletManager
    @EnvironmentObject private var uploader: Uploader
    @State private var urls: [URL] = []
    @State private var confirmDeleteAll = false

    var body: some View {
        List {
            if !urls.isEmpty { ServerSection() }
            ForEach(urls, id: \.lastPathComponent) { url in
                if url.lastPathComponent == bracelet.activeSegment?.lastPathComponent {
                    Label("\(url.deletingPathExtension().lastPathComponent) (in progress)", systemImage: "record.circle")
                        .foregroundStyle(Theme.redBright)
                        .listRowBackground(Theme.card)
                } else {
                    NavigationLink {
                        RecordingDetailView(url: url)
                    } label: {
                        RecordingRow(url: url).id("\(url.lastPathComponent)\(UploadMarker.isSent(url))")
                    }
                    .swipeActions {
                        Button("Delete", role: .destructive) { bracelet.delete(url); reload() }
                    }
                    .listRowBackground(Theme.card)
                }
            }
            if !urls.isEmpty {
                Button("Delete all", role: .destructive) { confirmDeleteAll = true }
                    .listRowBackground(Theme.card)
            }
        }
        .overlay { if urls.isEmpty { ContentUnavailableView("No recordings", systemImage: "waveform") } }
        .darkList(title: "Recordings")
        .confirmationDialog("Delete all finished files from the iPhone? Those not yet on the server will be lost.", isPresented: $confirmDeleteAll, titleVisibility: .visible) {
            Button("Delete all", role: .destructive) { bracelet.deleteAll(); reload() }
        }
        .onAppear(perform: reload)
        .onChange(of: bracelet.recordingsRevision) { reload() }
        .onChange(of: uploader.revision) { reload() }
    }

    private func reload() {
        urls = (try? bracelet.store?.segmentURLs()) ?? []
    }
}

private func loadSegment(_ url: URL) async -> SegmentContents? {
    await Task.detached { try? SegmentReader.read(url) }.value
}

private struct RecordingRow: View {
    let url: URL
    @State private var contents: SegmentContents?

    var body: some View {
        VStack(alignment: .leading) {
            if let contents {
                Text(Formats.dateTime.string(from: contents.startDate))
                Text("\(formatDuration(contents.audioDuration)) of audio" +
                     (contents.missingSequenceIDs > 0 ? " · losses reported" : "") +
                     (UploadMarker.isSent(url) ? " · on the server" : " · not uploaded yet"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text(url.deletingPathExtension().lastPathComponent)
            }
        }
        .task { contents = await loadSegment(url) }
    }
}

struct RecordingDetailView: View {
    @EnvironmentObject private var bracelet: BraceletManager
    @Environment(\.dismiss) private var dismiss
    let url: URL

    @State private var contents: SegmentContents?
    @State private var player: AVAudioPlayer?
    @State private var playing = false
    @State private var wav: URL?
    @State private var ogg: URL?
    @State private var errorText: String?
    @State private var confirmDelete = false

    var body: some View {
        List {
            if let contents {
                Section("Segment") {
                    LabeledContent("Start", value: Formats.dateTime.string(from: contents.startDate))
                    LabeledContent("Audio received", value: formatDuration(contents.audioDuration))
                    LabeledContent("Missing packets", value: "\(contents.missingSequenceIDs)")
                    if contents.startsAfterReconnect {
                        Text("Starts after a reconnection.")
                    }
                    if contents.truncated { Text("The end of the file is incomplete: whole frames are kept.") }
                }
                .listRowBackground(Theme.card)
            }
            Section("Listen") {
                Button(playing ? "Stop playback" : "Play", systemImage: playing ? "stop.fill" : "play.fill", action: togglePlay)
            }
            .listRowBackground(Theme.card)
            Section {
                if let wav { ShareLink("Share as WAV", item: wav) } else { Button("Prepare WAV") { wav = export(.wav) } }
                if let ogg { ShareLink("Share as Ogg Opus", item: ogg) } else { Button("Prepare Ogg Opus") { ogg = export(.ogg) } }
                ShareLink("Share the raw file (.bseg)", item: url)
            } header: {
                Text("Share")
            } footer: {
                Text("Besides the automatic upload to the wha. server, a file is only shared when you ask; the destination you choose may send it off the iPhone. Gaps are not replaced with silence in WAV and Ogg.")
            }
            .listRowBackground(Theme.card)
            if let errorText { Text(errorText).foregroundStyle(Theme.redBright).listRowBackground(Theme.card) }
            Button("Delete", role: .destructive) { confirmDelete = true }
                .listRowBackground(Theme.card)
        }
        .darkList(title: "Recording")
        .confirmationDialog("Delete this file from the iPhone? The server copy, if there is one, is kept.", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                stop()
                bracelet.delete(url)
                dismiss()
            }
        }
        .task {
            contents = await loadSegment(url)
            if contents == nil { errorText = "Unreadable file (iPhone locked or file damaged)." }
        }
        .task(id: playing) {
            while playing, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(300))
                if player?.isPlaying != true { playing = false }
            }
        }
        .onDisappear {
            stop()
            AudioExports.removeAll()
            wav = nil
            ogg = nil
        }
    }

    private func export(_ kind: ExportKind) -> URL? {
        do { return try AudioExports.make(from: url, kind: kind) }
        catch {
            errorText = "Export failed: \(error)"
            return nil
        }
    }

    private func togglePlay() {
        if playing { stop(); return }
        guard let file = wav ?? export(.wav) else { return }
        wav = file
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback)
            try AVAudioSession.sharedInstance().setActive(true)
            player = try AVAudioPlayer(contentsOf: file)
            playing = player?.play() ?? false
        } catch {
            errorText = "Playback failed: \(error.localizedDescription)"
        }
    }

    private func stop() {
        player?.stop()
        player = nil
        playing = false
    }
}
