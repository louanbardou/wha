import BraceletCore
import SwiftUI

/// Everything the screens show about the band, as one value: the real one, or the sample one.
struct BandFace: Equatable {
    var input = BandCondition.Input()
    var condition = BandCondition.listening
    var percent: Int?
    var remaining: TimeInterval?
    var bluetoothOn = true

    init(input: BandCondition.Input, now: Date) {
        self.input = input
        condition = .current(input, now: now)
        percent = input.percent
        remaining = input.remaining
        bluetoothOn = input.bluetoothOn
    }

    @MainActor
    static func current(_ bracelet: BraceletManager, _ music: MusicFilter, online: Bool, now: Date) -> BandFace {
        if let sample = WhaSample.face(now: now) { return sample }
        var i = BandCondition.Input()
        i.paired = bracelet.knownDevice != nil
        if case .bluetoothUnavailable = bracelet.link { i.bluetoothOn = false }
        i.connected = bracelet.link == .ready
        i.wantsRecording = bracelet.intent == .recording
        i.pauseUntil = bracelet.pauseEnd
        i.charging = bracelet.charging
        i.musicHeld = music.enabled && music.deletingNow
        i.musicDevice = music.phonePlaying ?? (music.current.name.isEmpty ? nil : music.current.name)
        i.still = bracelet.boardState == .still
        i.storageFull = bracelet.boardFull
        i.online = online
        i.percent = bracelet.batteryPercent
        i.remaining = bracelet.batteryLog.remaining
        i.lastSeen = bracelet.lastSeen
        i.pairingLost = bracelet.pairingLost
        return BandFace(input: i, now: now)
    }
}

/// Reads the band's state again at each change, and every 20 s for the durations.
struct WithBandFace<Content: View>: View {
    @EnvironmentObject private var bracelet: BraceletManager
    @EnvironmentObject private var music: MusicFilter
    @EnvironmentObject private var store: WhaStore
    @ViewBuilder let content: (BandFace, Date) -> Content

    var body: some View {
        TimelineView(.periodic(from: .now, by: 20)) { timeline in
            let now = max(timeline.date, Date())
            content(BandFace.current(bracelet, music, online: store.online, now: now), now)
        }
    }
}

/// Pause, +30 min and resume, with a word when the band cannot obey.
@MainActor
enum BandControls {
    static func pause(_ bracelet: BraceletManager, _ store: WhaStore, extending end: Date?) {
        apply(bracelet, store, seconds: AppPause.seconds(extending: end, now: Date()))
    }

    static func resume(_ bracelet: BraceletManager, _ store: WhaStore) { apply(bracelet, store, seconds: 0) }

    private static func apply(_ bracelet: BraceletManager, _ store: WhaStore, seconds: UInt32) {
        if store.isSample { WhaSample.pause(seconds); store.objectWillChange.send(); return }
        if !bracelet.pauseBand(seconds: seconds) { store.show("Bring your band closer to your phone.") }
    }
}
