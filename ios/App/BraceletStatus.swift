import BraceletCore
import SwiftUI

/// A value copy of everything the Settings screen and the status dot show, so that the wording is decided
/// in one place (and the DEBUG sample data can stand in for the managers).
struct BraceletStatus {
    var link: LinkState
    var intent: RecordingIntent
    var paired: Bool
    var receivingAudio: Bool
    var batteryPercent: Int?
    var usbPowered: Bool
    var charging: Bool
    var canRecord: Bool
    var lastSync: Date?
    var pending: Int
    var batteryCaption: String? = nil
    var isSample = false
    var micHold: MicHold? = nil


    var ready: Bool { link == .ready }

    private var bluetoothOff: Bool {
        if case .bluetoothUnavailable = link { return true }
        return false
    }

    var connectionTitle: String {
        switch link {
        case .bluetoothUnavailable: return "Bluetooth unavailable"
        case .idle: return paired ? "Band not connected" : "No band paired"
        case .scanning: return "Searching for a band…"
        case .connecting: return "Waiting for the band…"
        case .discovering: return "Connecting…"
        case .ready: return "Band connected"
        case .incompatible: return "Band incompatible"
        }
    }

    /// Why the connection card needs an explanation, if it does.
    var connectionProblem: String? {
        switch link {
        case .bluetoothUnavailable(let why), .incompatible(let why): return why
        case .connecting where paired: return "It reconnects automatically when it is in range."
        default: return nil
        }
    }

    // MARK: Battery (an estimate; never invent a value)

    var batteryValue: String { batteryPercent.map { "\($0)%" } ?? "—" }

    var batteryDescription: String {
        if let batteryCaption { return batteryCaption }
        if batteryPercent != nil {
            return charging ? "Battery · charging" : "Battery · estimated from voltage"
        }
        if !ready { return "Battery · unavailable while not connected" }
        if charging { return "Charging · level unavailable" }
        if usbPowered { return "USB power · level unavailable" }
        return "Battery · unavailable"
    }

    var batteryColor: Color {
        guard let percent = batteryPercent else { return Theme.track }
        if percent <= 15 { return Theme.redBright }
        return percent <= 30 ? Theme.orange : Theme.green
    }

    // MARK: Status row

    var statusText: String {
        switch intent {
        case .recording:
            if let text = micHold?.text { return ready ? text : "Out of range · \(text.lowercased())" }
            if !ready { return "Out of range · band keeps recording" }
            return receivingAudio ? "Listening" : "Armed · no audio received"
        case .paused:
            if charging { return "Charging · stopped" }
            return ready ? "Stopped" : "Stopped · out of range"
        case .stopped:
            if bluetoothOff { return "Bluetooth unavailable" }
            if !paired { return "No band" }
            if !ready { return link == .connecting ? "Out of range" : "Not connected" }
            return charging ? "Charging" : "Off"
        }
    }

    // MARK: Status dot

    enum Indicator {
        case connected, listening, noAudio, outOfRange, paused, disconnected, still, micPaused

        var label: String? {
            switch self {
            case .connected: return nil
            case .listening: return "REC"
            case .noAudio: return "NO AUDIO"
            case .outOfRange: return "REC · OUT OF RANGE"
            case .paused: return "STOPPED"
            case .disconnected: return "OFFLINE"
            case .still: return "STILL"
            case .micPaused: return "PAUSED"
            }
        }

        var color: Color {
            switch self {
            case .connected, .listening: return Theme.green
            case .noAudio, .outOfRange, .paused: return Theme.orange
            case .disconnected, .still: return Theme.textMuted
            case .micPaused: return Theme.orange
            }
        }

        var spoken: String {
            switch self {
            case .connected: return "Band connected, not recording"
            case .listening: return "Recording"
            case .noAudio: return "Recording armed, no audio received"
            case .outOfRange: return "Recording, band out of range and keeping the audio"
            case .paused: return "Recording stopped"
            case .disconnected: return "Band not connected, not recording"
            case .still: return "Still, microphone off"
            case .micPaused: return "Paused, microphone off"
            }
        }
    }

    var indicator: Indicator {
        switch intent {
        case .recording:
            switch micHold {
            case .still: return .still
            case .paused: return .micPaused
            case nil: break
            }
            if !ready { return .outOfRange }
            return receivingAudio ? .listening : .noAudio
        case .paused: return .paused
        case .stopped: return ready ? .connected : .disconnected
        }
    }
}

extension MicHold {
    var text: String {
        switch self {
        case .still: return "Still"
        case .paused(let until): return "Paused until \(Formats.time.string(from: until))"
        }
    }
}

extension BraceletStatus {
    @MainActor
    init(_ bracelet: BraceletManager, _ uploader: Uploader) {
        self.init(link: bracelet.link, intent: bracelet.intent, paired: bracelet.knownDevice != nil,
                  receivingAudio: bracelet.receivingAudio, batteryPercent: bracelet.batteryPercent,
                  usbPowered: bracelet.usbPowered, charging: bracelet.charging,
                  canRecord: bracelet.store != nil, lastSync: uploader.lastSuccess, pending: uploader.pending)
        micHold = bracelet.micHold
    }

    /// The live state, or the mockup's values when a DEBUG build is launched with `-sampleData`.
    @MainActor
    static func current(_ bracelet: BraceletManager, _ uploader: Uploader) -> BraceletStatus {
        #if DEBUG
        if let sample = DebugOptions.sampleStatus { return sample }
        #endif
        return BraceletStatus(bracelet, uploader)
    }
}

/// The status dot shown at the top right of every screen. Colour, shape and a short label all differ between
/// states. While a session exists it opens stop/start; otherwise it leads to Settings.
struct RecordingIndicator: View {
    @EnvironmentObject private var bracelet: BraceletManager
    @EnvironmentObject private var uploader: Uploader
    @Environment(\.openSettingsTab) private var openSettings
    var compact = false

    var body: some View {
        let status = BraceletStatus.current(bracelet, uploader)
        if status.intent == .stopped {
            Button(action: openSettings) { mark(status.indicator) }
                .accessibilityLabel(status.indicator.spoken)
                .accessibilityHint("Opens Settings")
        } else {
            Menu {
                Button("Open Settings", systemImage: "gearshape", action: openSettings)
            } label: {
                mark(status.indicator)
            }
            .accessibilityLabel(status.indicator.spoken)
            .accessibilityHint("Shows recording controls")
        }
    }

    private func mark(_ indicator: BraceletStatus.Indicator) -> some View {
        HStack(spacing: 6) {
            // In a navigation bar there is only room for the label while a session exists.
            if let label = indicator.label, !(compact && indicator == .disconnected) {
                Text(compact && indicator == .outOfRange ? "REC" : label)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(indicator.color)
                    .lineLimit(1)
                    .fixedSize()
            }
            shape(indicator).frame(width: 12, height: 12)
        }
        .padding(.horizontal, compact && indicator.label != nil ? 6 : 0)
        .frame(minWidth: 32, minHeight: 32, alignment: compact ? .center : .trailing)
        .contentShape(Rectangle())
    }

    @ViewBuilder private func shape(_ indicator: BraceletStatus.Indicator) -> some View {
        switch indicator {
        case .connected, .listening, .noAudio:
            Circle().fill(indicator.color)
        case .outOfRange:
            ZStack {
                Circle().strokeBorder(indicator.color, lineWidth: 2)
                Circle().fill(indicator.color).frame(width: 4, height: 4)
            }
        case .still:
            Circle().strokeBorder(indicator.color, lineWidth: 2)
        case .paused, .micPaused:
            HStack(spacing: 3) {
                RoundedRectangle(cornerRadius: 1).frame(width: 4)
                RoundedRectangle(cornerRadius: 1).frame(width: 4)
            }
            .foregroundStyle(indicator.color)
        case .disconnected:
            Circle().strokeBorder(indicator.color, lineWidth: 2)
        }
    }
}

private struct OpenSettingsTabKey: EnvironmentKey {
    static let defaultValue: () -> Void = {}
}

extension EnvironmentValues {
    var openSettingsTab: () -> Void {
        get { self[OpenSettingsTabKey.self] }
        set { self[OpenSettingsTabKey.self] = newValue }
    }
}
