import SwiftUI

/// Settings > Preferences & privacy.
struct PreferencesView: View {
    @EnvironmentObject private var bracelet: BraceletManager

    var body: some View {
        Form {
            Section {
                Picker("Keep on iPhone", selection: $bracelet.retentionDays) {
                    Text("1 day").tag(1)
                    Text("7 days").tag(7)
                    Text("30 days").tag(30)
                    Text("90 days").tag(90)
                    Text("No limit").tag(0)
                }
                Picker("Segment length", selection: $bracelet.segmentMinutes) {
                    ForEach([1, 5, 15], id: \.self) { Text("\($0) min").tag($0) }
                }
            } footer: {
                Text("Automatic cleanup only removes files the server has confirmed. Those older than the chosen period are deleted at launch, when you return to the app or when a segment ends. iOS cannot guarantee deletion at an exact time.")
            }
            .listRowBackground(Theme.card)
            Section {
                Toggle("Skip silence on the band", isOn: $bracelet.skipSilence)
            } footer: {
                Text("The band only sends audio when the sound rises above the surrounding noise, with about 1 s before and 4 s after. It detects sound, not speech: a long noise gets through, and a single short word after a silence is dropped. Skipped audio is lost for good: turn this off if you must not miss anything.")
            }
            .listRowBackground(Theme.card)
            Section("Consent") {
                Text("Tell the people around you and get their consent before recording.")
            }
            .listRowBackground(Theme.card)
            Section("How recording works") {
                Text("With no iPhone in range, the band keeps recording and holds about 11 minutes. Stop turns its microphone off; out of range, it only stops when it reconnects, and what it captured after you tapped is discarded. While charging, recording turns off automatically. The band has no recording light: this app is what shows that the microphone is on.")
                if bracelet.notificationsDenied {
                    Text("Notifications are off: no reminder will appear while the app is in the background. Turn them on in iOS Settings.")
                        .foregroundStyle(Theme.redBright)
                }
            }
            .listRowBackground(Theme.card)
            Section("Privacy") {
                Text("Every finished audio file is uploaded to the wha. server over HTTPS, including on cellular data. If your server sits behind a proxy or CDN, that service decrypts the traffic on the way. The server deletes nothing. On the iPhone, files are excluded from iCloud backup.")
            }
            .listRowBackground(Theme.card)
        }
        .darkList(title: "Preferences & privacy")
    }
}
