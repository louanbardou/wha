import SwiftUI

/// Settings > Bracelet: scan, select and forget.
struct BraceletView: View {
    @EnvironmentObject private var bracelet: BraceletManager
    @EnvironmentObject private var uploader: Uploader
    @State private var confirmForget = false

    var body: some View {
        let status = BraceletStatus.current(bracelet, uploader)
        List {
            if let message = bracelet.message {
                Section {
                    Label(message, systemImage: "exclamationmark.triangle")
                    Button("Dismiss") { bracelet.message = nil }
                }
                .listRowBackground(Theme.card)
            }
            Section("Connection") {
                Text(status.connectionTitle)
                if let problem = status.connectionProblem {
                    Text(problem).font(.footnote).foregroundStyle(Theme.textMuted)
                }
                if bracelet.link == .scanning {
                    Button("Stop searching") { bracelet.stopScan() }
                } else if bracelet.knownDevice == nil {
                    Button("Search for a band") { bracelet.scan() }
                        .disabled(isBluetoothUnavailable)
                }
                if bracelet.knownDevice != nil {
                    Button("Forget this band", role: .destructive) { confirmForget = true }
                }
            }
            .listRowBackground(Theme.card)
            if bracelet.link == .scanning {
                Section {
                    if bracelet.discovered.isEmpty {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Looking nearby…").foregroundStyle(Theme.textMuted)
                        }
                    }
                    ForEach(bracelet.discovered) { item in
                        Button { bracelet.select(item) } label: {
                            LabeledContent(item.name,
                                           value: item.rssi.map { "\($0) dBm" } ?? "already connected")
                        }
                    }
                } header: {
                    Text("Found")
                } footer: {
                    Text("Tap your band to pair it.")
                }
                .listRowBackground(Theme.card)
            }
        }
        .darkList(title: "Band")
        .confirmationDialog("Forget this band? Any recording is stopped.",
                            isPresented: $confirmForget, titleVisibility: .visible) {
            Button("Forget band", role: .destructive) { bracelet.forgetDevice() }
        }
    }

    private var isBluetoothUnavailable: Bool {
        if case .bluetoothUnavailable = bracelet.link { return true }
        return false
    }
}
