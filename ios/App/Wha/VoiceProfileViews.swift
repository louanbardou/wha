import BraceletCore
import SwiftUI
import UIKit

/// What the open account holds for voice: consent, reading to send, voice print. One folder per account.
/// Nothing is sent without the user's consent; the print is computed by the server from the reading
/// made into the band's microphone.
@MainActor
final class VoiceAccount: ObservableObject {
    @Published private(set) var local = VoiceLocal()
    /// A reading is waiting and the last pass could not place it.
    @Published private(set) var stalled = false
    /// Demonstration or sample data: no band, no network, a fake server.
    let isSample: Bool
    /// Sends one segment of the reading right away (wired to the band's upload).
    var uploadSegment: (String) async -> VoiceUpload = { _ in .later }
    private let owner: () -> String
    private let client = VoiceClient()
    private var queue: Task<Void, Never>?
    private let sampleFolder: VoiceFolder?

    init(isSample: Bool, owner: @escaping () -> String) {
        self.isSample = isSample
        self.owner = owner
        if isSample {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("voice-sample-\(UUID().uuidString)")
            sampleFolder = VoiceFolder(directory: directory)
        } else {
            sampleFolder = nil
        }
        #if DEBUG
        if isSample, let sampleFolder { Self.applySample(to: sampleFolder) }
        #endif
        reload()
    }

    private static func directory(_ owner: String) -> VoiceFolder {
        VoiceFolder(directory: URL.applicationSupportDirectory.appendingPathComponent("VoicePrint", isDirectory: true)
            .appendingPathComponent(VoiceFolder.name(owner: owner), isDirectory: true),
                    protection: .completeUntilFirstUserAuthentication)
    }

    private var folder: VoiceFolder { sampleFolder ?? Self.directory(owner()) }

    /// Without an account or key, there would be nobody to send the reading to.
    var canSend: Bool { isSample || !JournalAuth.token(.read).isEmpty }

    var summary: VoiceSummary { folder.summary(online: !stalled) }

    func reload() {
        let value = folder.local
        if value != local { local = value }
        stalled = value.request?.enrolSent == false && stalled
    }

    // MARK: - What the user wants

    func agree() { folder.agree(); reload() }
    func decline() { folder.decline(); reload() }

    func turnOff() {
        folder.withdraw()
        reload()
        Task { await sync() }
    }

    func begin(_ request: VoiceRequest) { folder.begin(request); reload() }
    func cancelReading() { folder.cancelReading(); reload() }
    func fail(_ failure: VoiceFailure) { folder.fail(failure); reload() }
    func clearFailure() { folder.update { $0.failure = nil }; reload() }

    /// - Returns: true if the server confirmed; otherwise the erasure stays owed and will be requested again.
    func delete() async -> Bool {
        folder.requestDeletion()
        reload()
        await sync()
        return !local.deletionOwed
    }

    /// The account is about to be deleted: erasing the voice goes first. False until the server has confirmed it.
    func eraseBeforeAccountDeletion() async -> Bool {
        let value = folder.local
        guard value.agreed || value.deletionOwed || value.request != nil || value.server != nil || value.consentOwed != nil
        else { return true }
        return await delete()
    }

    /// Sign-out: a reading that was waiting will not leave under another account.
    func discard(owner: String) {
        if isSample { folder.discardReading() } else { Self.directory(owner).discardReading() }
    }

    /// The account has just been deleted.
    func forget(owner: String) {
        guard !isSample else { return }
        Self.directory(owner).removeAll()
        reload()
    }

    // MARK: - Sending

    /// One pass to the server: what is owed first, then the waiting reading.
    /// - Parameter refresh: also asks the server where the print stands.
    func sync(refresh: Bool = false) async {
        let previous = queue
        let task = Task { @MainActor in
            await previous?.value
            let owner = owner(), token = JournalAuth.token(.read), folder = self.folder
            let value = folder.local
            let due = value.deletionOwed || value.consentOwed != nil || value.request != nil || refresh
            guard due, isSample || !token.isEmpty else { reload(); return }
            let background = UIApplication.shared.beginBackgroundTask()
            // The account may have changed during the wait: nothing then leaves under another token.
            let same = { self.isSample || (owner == self.owner() && token == JournalAuth.token(.read)) }
            let routes = isSample ? sampleRoutes() : VoiceRoutes(client: client, token: token) { [weak self] name in
                guard let self, same() else { return .later }
                return await self.uploadSegment(name)
            }
            if isSample || same() { await folder.sync(routes, discover: refresh) }
            let after = folder.local
            stalled = after.request != nil && !(after.request?.enrolSent ?? true)
            reload()
            UIApplication.shared.endBackgroundTask(background)
        }
        queue = task
        await task.value
    }

    // MARK: - Sample screens and UI tests

    #if DEBUG
    /// `-voiceState`: notset, pending, checking, on, deleting, failed (with `-voiceFailure <reason>`).
    private static func applySample(to folder: VoiceFolder) {
        guard let state = DebugOptions.value(after: "-voiceState") else { return }
        let request = VoiceRequest(id: "sample", startMs: 1_800_000_000_000, endMs: 1_800_000_045_000, segments: ["sample.seg"],
                                   createdMs: Int(Date().timeIntervalSince1970 * 1000))
        folder.update { value in
            switch state {
            case "notset": value.agreed = true
            case "pending": value.agreed = true; value.request = request
            case "checking": value.agreed = true; value.request = request; value.request?.enrolSent = true
            case "on":
                value.agreed = true
                value.server = VoiceServerState(state: .ready, textVersion: VoiceReading.textVersion, enrolledAt: "2026-12-06T09:00:00Z")
            case "deleting": value.deletionOwed = true
            case "failed":
                let reason = DebugOptions.value(after: "-voiceFailure")
                value.agreed = reason != "off"
                value.failure = reason == "off" ? .off : VoiceFailure(reason: reason)
            default: break
            }
        }
    }
    #endif

    /// A fake server: `-voiceResult` ready (default), slow, network, or a reason (too_short, too_noisy, several_voices,
    /// music, gaps, failed); `-voiceDelete network`: the erasure is not confirmed.
    private func sampleRoutes() -> VoiceRoutes {
        #if DEBUG
        let result = DebugOptions.value(after: "-voiceResult") ?? "ready"
        let deleteFails = DebugOptions.value(after: "-voiceDelete") == "network"
        #else
        let result = "ready", deleteFails = false
        #endif
        let down = result == "network"
        return VoiceRoutes(
            delete: { deleteFails ? .unreachable : .ok(true) },
            consent: { _ in down ? .unreachable : .ok(true) },
            upload: { _ in down ? .later : .sent },
            enrol: { _ in down ? .unreachable : .ok(true) },
            status: {
                switch result {
                case "ready": return .ok(VoiceServerState(state: .ready, textVersion: VoiceReading.textVersion,
                                                          enrolledAt: ISO8601DateFormatter().string(from: Date().addingTimeInterval(60))))
                case "slow", "network": return .ok(VoiceServerState(state: .waiting))
                default: return .ok(VoiceServerState(state: .failed, reason: result))
                }
            })
    }
}

/// "Your voice": an onboarding step and a Help page. A single path: consent, preparation, reading,
/// sending, result.
struct VoiceView: View {
    enum Page: Equatable { case overview, start, reading, sending, saved, failed }

    @EnvironmentObject private var store: WhaStore
    @EnvironmentObject private var bracelet: BraceletManager
    @ObservedObject var voice: VoiceAccount
    let standalone: Bool
    let back: () -> Void
    var done: () -> Void = {}

    @State private var page: Page
    @State private var already = false
        @State private var confirmDelete = false
    @State private var busy = false
    @State private var started: Date?
    @State private var tick = Date()
    @State private var handingOver = false
    @State private var sendingSince = Date()
    @State private var finishing = false
    /// Instants of the reading, and those where the band heard a voice.
    @State private var ticks = 0
    @State private var voiced = 0
    @Environment(\.scenePhase) private var scenePhase

    init(voice: VoiceAccount, standalone: Bool, back: @escaping () -> Void, done: @escaping () -> Void = {}) {
        self.voice = voice
        self.standalone = standalone
        self.back = back
        self.done = done
        // One screen to set the voice up; the overview (read again, delete) only once there is something to manage.
        let manage: Bool
        switch voice.summary {
        case .off, .notSet: manage = false
        default: manage = standalone
        }
        if case .on = voice.summary { _already = State(initialValue: true) }
        var first: Page = manage ? .overview : .start
        if WhaSimple.enabled, !standalone, case .on = voice.summary { first = .saved }
        _page = State(initialValue: first)
    }

    // MARK: - Time and band state

    /// UI tests speed up the reading and sending time (`-voiceSpeed 40`).
    private var speed: Double {
        #if DEBUG
        if voice.isSample, let value = DebugOptions.value(after: "-voiceSpeed"), let speed = Double(value) { return max(speed, 1) }
        #endif
        return 1
    }

    private var timer: ReadingTimer? { started.map { ReadingTimer(start: $0, speed: speed) } }

    private var readiness: VoiceReadiness {
        #if DEBUG
        if voice.isSample {
            switch DebugOptions.value(after: "-voiceBand") {
            case "disconnected": return .notConnected
            case "charging": return .onCharger
            case "paused": return .paused
            case "backlog": return .catchingUp(minutes: 4)
            case "noisy": return .noisy
            default: return .ready
            }
        }
        #endif
        let recent = bracelet.soundHistory.filter { Date().timeIntervalSince($0.time) < 5 }.map(\.sound)
        return VoiceReadiness.evaluate(
            connected: bracelet.link == .ready, charging: bracelet.charging || bracelet.usbPowered,
            paused: bracelet.boardState == .paused || bracelet.intent == .stopped,
            backlogSeconds: Double(bracelet.boardBacklog) * BraceletProtocol.frameDurationSeconds,
            catchUpRate: bracelet.bestCatchUp, ambientDecibels: VoiceLevel.ambient(recent))
    }

    private var hearing: Bool {
        #if DEBUG
        if voice.isSample { return DebugOptions.value(after: "-voiceHearing") != "no" }
        #endif
        return VoiceLevel.hearing(bracelet.soundHistory.filter { Date().timeIntervalSince($0.time) < 3 }.map(\.sound))
    }

    private var language: String? { Bundle.main.preferredLocalizations.first }

    // MARK: - Body

    @ViewBuilder private var pageContent: some View {
        switch page {
        case .overview: overview
        case .start: start
        case .reading: reading
        case .sending: sending
        case .saved: saved
        case .failed: failed
        }
    }

    var body: some View {
        let tracked = screen
            .whaScreen(WhaSimple.enabled ? Wha.background : Wha.black)
            .task { await opened() }
            .task(id: page) { await watch(page) }
        return tracked
            .onChange(of: voice.local) { _, _ in follow() }
            .onChange(of: page) { _, now in levelWanted(now) }
            .onChange(of: scenePhase) { _, phase in sceneChanged(phase) }
            .onDisappear { leave() }
    }

    private func opened() async {
        voice.reload()
        #if DEBUG
        if voice.isSample, DebugOptions.value(after: "-voiceRead") == "yes" { startReading() }
        #endif
        await voice.sync(refresh: true)
    }

    private func levelWanted(_ now: Page) {
        bracelet.setViewingLevel(now == .start || now == .reading, by: "voice")
    }

    private func sceneChanged(_ phase: ScenePhase) {
        if phase == .background, page == .reading { abandonReading(.disconnected) }
    }

    private var screen: some View {
        ZStack {
            WhaPage(background: WhaSimple.enabled ? Wha.background : Wha.black, back: backTitle, onBack: goBack) {
                pageContent
            } footer: {
                footer
            }
            .accessibilityHidden(confirmDelete)
            if confirmDelete {
                WhaConfirm(title: "Delete your voice print?",
                           message: "The print, its voice vectors and all labels are deleted from your server. Your recordings and journal stay.",
                           keep: "Keep it", destroy: "Delete", busy: busy, onKeep: { confirmDelete = false }) {
                    busy = true
                    Task {
                        let confirmed = await voice.delete()
                        busy = false
                        confirmDelete = false
                        if !confirmed { store.show("Will be deleted once the server can be reached.", for: .seconds(4)) }
                    }
                }
            }
        }
    }

    private var backTitle: String? {
        if WhaSimple.enabled { return standalone && already ? "Back" : nil }
        switch page {
        case .overview: return standalone ? "Back" : nil
        case .start: return "Back"
        case .reading, .sending, .saved, .failed: return nil
        }
    }

    private func goBack() {
        if WhaSimple.enabled {
            // During a re-reading: give up without restarting.
            if page == .reading { abandonReading(nil); page = .overview }
            else if page == .start, voice.summary != .off, voice.summary != .notSet { page = .overview }
            else { back() }
            return
        }
        if page == .start, voice.summary != .off, voice.summary != .notSet, standalone { page = .overview } else { back() }
    }

    /// End of the screen: silence filtering comes back, the reading in progress is abandoned.
    private func leave() {
        bracelet.setViewingLevel(false, by: "voice")
        if page == .reading { abandonReading(nil) } else { bracelet.endVoiceReadingHold() }
    }

    // MARK: - V1 · One screen: the consent sentence, the band's state, one button

    static let consentSentence = "Tapping Start, you agree that your server makes a voice print (biometric data) from this reading, only to recognise your sentences. Delete it any time in Help."

    /// Nothing to read here: the reading starts by itself. Only what prevents it is shown.
    private var start: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let failure = voice.local.failure {
                Text(failure.message).font(Wha.font(16)).lineSpacing(3).foregroundStyle(Wha.flame).accessibilityIdentifier("voiceFailure")
            }
            if readiness != .ready {
                HStack(spacing: 10) {
                    Circle().fill(Wha.flame).frame(width: 9, height: 9).accessibilityHidden(true)
                    Text(readiness.line).font(Wha.font(18, 600)).accessibilityIdentifier("voiceStatus")
                }
            }
            if readiness == .paused {
                Button("Resume") { resumeBand() }.buttonStyle(WhaOutlineStyle()).accessibilityIdentifier("voiceResume")
            }
            if !voice.canSend {
                Text("Sign in to make your voice print.").font(Wha.font(15)).foregroundStyle(Wha.muted)
            }
        }
    }

    private func resumeBand() {
        if voice.isSample { return }
        if bracelet.intent == .stopped { bracelet.resumeByUser() } else { BandControls.resume(bracelet, store) }
    }

    // MARK: - V3 · Reading

    /// The text in large type scrolling by itself, like a prompter. Nothing to touch.
    private var reading: some View {
        let elapsed = timer?.elapsed(at: tick) ?? 0
        return VStack(alignment: .leading, spacing: 16) {
            ProgressView(value: min(elapsed / Karaoke.seconds, 1)).tint(Wha.accent)
                .accessibilityIdentifier("voiceProgress")
            if !hearing {
                Text("Your band is not picking up your voice").font(Wha.font(15, 600)).foregroundStyle(Wha.flame)
                    .accessibilityIdentifier("voiceHearing")
            }
            Karaoke(text: VoiceReading.text(language: "en"), elapsed: elapsed).padding(.top, 32)
        }
    }

    // MARK: - V4 · Sending

    private var sending: some View {
        let request = voice.local.request
        let step: String
        if handingOver || request == nil { step = "Getting the recording from your band…" }
        else if request?.enrolSent == true { step = "Received. Checking the recording…" }
        else { step = "Sending to your server…" }
        let late = request?.enrolSent == false && Date().timeIntervalSince(sendingSince) * speed >= 60
        return VStack(spacing: 24) {
            ProgressView().controlSize(.large).tint(Wha.accent)
            Text(step).font(Wha.font(30, 600, relativeTo: .title1)).multilineTextAlignment(.center)
                .accessibilityIdentifier("voiceStep")
            if late {
                Text("Not sent yet. The recording is kept and will be sent when possible.")
                    .font(Wha.font(20)).lineSpacing(4).multilineTextAlignment(.center)
                    .foregroundStyle(Wha.muted).accessibilityIdentifier("voiceLate")
            }
        }
        .frame(maxWidth: .infinity, minHeight: 500)
    }

    // MARK: - V5 · Result and failures

    private var saved: some View {
        VStack(spacing: 20) {
            Text("Done").font(Wha.font(72, 700, relativeTo: .largeTitle))
            Text("Your voice is set up.").font(Wha.font(32, 600, relativeTo: .title1)).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, minHeight: 500)
    }

    @ViewBuilder private var failed: some View {
        if WhaSimple.enabled {
            VStack(spacing: 24) {
                Text("Try again").font(Wha.font(52, 700, relativeTo: .largeTitle))
                Text(voice.local.failure?.message ?? VoiceFailure.failed.message)
                    .font(Wha.font(28, 600, relativeTo: .title2)).lineSpacing(6).accessibilityIdentifier("voiceFailure")
            }
            .multilineTextAlignment(.center).frame(maxWidth: .infinity, minHeight: 500)
        } else {
            fullFailed
        }
    }

    private var fullFailed: some View {
        VStack(alignment: .leading, spacing: 14) {
            WhaTitle(text: "Your voice", size: 32)
            Text(voice.local.failure?.message ?? VoiceFailure.failed.message).font(Wha.font(17)).lineSpacing(3)
                .foregroundStyle(Wha.flame).accessibilityIdentifier("voiceFailure")
        }
    }

    // MARK: - Help › Your voice

    @ViewBuilder private var overview: some View {
        if WhaSimple.enabled, case .on = voice.summary {
            VStack(spacing: 20) {
                Text("Done").font(Wha.font(72, 700, relativeTo: .largeTitle)).accessibilityIdentifier("voiceState")
                Text("Your voice is set up.").font(Wha.font(32, 600, relativeTo: .title1)).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, minHeight: 500)
        } else {
            fullOverview
        }
    }

    private var fullOverview: some View {
        let value = voice.local
        let summary = voice.summary
        return VStack(alignment: .leading, spacing: 14) {
            WhaTitle(text: "Your voice", size: 32)
            Text(summary.line).font(Wha.font(17, 600)).foregroundStyle(Wha.text).accessibilityIdentifier("voiceState")
            if let failure = value.failure {
                Text(failure.message).font(Wha.font(16)).lineSpacing(3).foregroundStyle(Wha.flame).accessibilityIdentifier("voiceFailure")
            }
            switch summary {
            case .off:
                Text("wha. can mark which sentences in your recordings are yours, from a short reading at your wrist.")
                    .font(Wha.font(16)).lineSpacing(3).foregroundStyle(Wha.muted)
            case .notSet:
                Text("Read a short text to make your voice print.").font(Wha.font(16)).foregroundStyle(Wha.muted)
            case .waitingToSend:
                Text("Waiting for your server").font(Wha.font(16)).foregroundStyle(Wha.muted).accessibilityIdentifier("voiceWaiting")
            case .sending:
                Text("Sending to your server…").font(Wha.font(16)).foregroundStyle(Wha.muted)
            case .checking:
                Text("Received. Checking the recording…").font(Wha.font(16)).foregroundStyle(Wha.muted)
            case .on(let since):
                Text(since.map { "Set on \(Self.day($0)), from your reading" } ?? "Set from your reading")
                    .font(Wha.font(16)).foregroundStyle(Wha.muted).accessibilityIdentifier("voiceSince")
            case .deleting:
                Text("Will be deleted once the server can be reached.").font(Wha.font(16)).lineSpacing(3)
                    .foregroundStyle(Wha.muted).accessibilityIdentifier("voiceDeleting")
            }
        }
    }

    private static func day(_ date: Date) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "d MMM"
        return format.string(from: date)
    }

    // MARK: - Boutons

    @ViewBuilder private var footer: some View {
        switch page {
        case .start:
            // Onboarding: the reading is a required step; "Later" only when it cannot be done now.
            if !standalone && (!readiness.canStart || !voice.canSend) { WhaQuietButton(title: "Later", action: done) }
        case .reading:   // stops and sends by itself
            EmptyView()
        case .sending:
            if WhaSimple.enabled {
                // "Done" only appears once the sound has been checked; offline, one can continue.
                if voice.local.request?.enrolSent == false && Date().timeIntervalSince(sendingSince) * speed >= 60 {
                    WhaQuietButton(title: "Continue without waiting") { if standalone { back() } else { done() } }
                }
            } else {
            Button { if standalone { back() } else { done() } } label: { Text("Done").font(Wha.font(24, 700)).padding(.vertical, 10) }.buttonStyle(WhaPrimaryStyle())
            }
        case .saved:
            Button { voice.clearFailure(); if standalone && !WhaSimple.enabled { back() } else { done() } } label: { Text("Continue").font(Wha.font(24, 700)).padding(.vertical, 10) }.buttonStyle(WhaPrimaryStyle())
        case .failed:
            let failure = voice.local.failure ?? .failed
            Button(failure.action) {
                voice.clearFailure()
                if failure == .off { page = .start } else { voice.agree(); startReading(); if page == .failed { page = .start } }
            }.buttonStyle(WhaPrimaryStyle())
            WhaQuietButton(title: "Later") { voice.clearFailure(); if standalone { page = .overview } else { done() } }
        case .overview:
            overviewButtons
        }
    }

    @ViewBuilder private var overviewButtons: some View {
        let value = voice.local
        switch voice.summary {
        case .off:
            Button("Turn on") { voice.clearFailure(); page = .start }.buttonStyle(WhaPrimaryStyle())
        case .notSet:
            Button(value.failure?.action ?? "Read the text") { voice.clearFailure(); page = .start }.buttonStyle(WhaPrimaryStyle())
            WhaQuietButton(title: "Turn off") { voice.turnOff() }
        case .sending, .checking, .waitingToSend:
            Button("Cancel reading") { voice.cancelReading() }.buttonStyle(WhaOutlineStyle())
        case .on:
            if WhaSimple.enabled, value.failure == nil {
                Button { done() } label: { Text("Continue").bigButton() }.buttonStyle(WhaPrimaryStyle()).accessibilityIdentifier("voiceContinue")
            } else {
                Button(value.failure?.action ?? "Read again") { voice.clearFailure(); page = .start }.buttonStyle(WhaPrimaryStyle())
            }
            if !WhaSimple.enabled { WhaQuietButton(title: "Delete my voice print") { confirmDelete = true } }
        case .deleting:
            EmptyView()
        }
    }

    // MARK: - Reading: flow

    private func startReading() {
        guard readiness.canStart else { return }
        voice.clearFailure()
        if voice.isSample {
            started = Date()
        } else {
            guard let start = bracelet.beginVoiceReading() else { return }
            started = start
        }
        tick = Date()
        ticks = 0; voiced = 0
        page = .reading
    }

    /// No reading without a band: if it disconnects, the reading is not finished.
    private func abandonReading(_ failure: VoiceFailure?) {
        bracelet.endVoiceReadingHold()
        started = nil
        if let failure { voice.fail(failure); if page == .reading { page = .failed } }
        else if page == .reading { page = .start }
    }

    private func finishReading() async {
        guard let start = started, !finishing else { return }
        finishing = true
        defer { finishing = false }
        let end = min(Date(), start.addingTimeInterval(voice.isSample ? .infinity : VoiceReading.maximumSeconds))
        started = nil
        // Nobody spoke (or hardly): say so right away, without sending anything.
        if WhaSimple.enabled, ticks > 0, Double(voiced) / Double(ticks) < 0.5 {
            bracelet.endVoiceReadingHold()
            return fail(.tooShort)
        }
        handingOver = true
        sendingSince = Date()
        page = .sending
        var names: [String] = []
        if voice.isSample {
            try? await Task.sleep(for: .seconds(0.8 / speed))
            names = ["sample.seg"]
        } else {
            let spans = await bracelet.finishVoiceReading(from: start, to: end)
            bracelet.endVoiceReadingHold()
            guard let spans else { handingOver = false; return fail(.disconnected) }
            names = SegmentSpan.covering(spans, from: Self.ms(start), to: Self.ms(end))
        }
        handingOver = false
        guard !names.isEmpty else { return fail(.gaps) }
        voice.begin(VoiceRequest(startMs: Self.ms(start), endMs: Self.ms(end), segments: names, createdMs: Self.ms(Date())))
        sendingSince = Date()
        await voice.sync()
    }

    private func fail(_ failure: VoiceFailure) {
        voice.fail(failure)
        page = .failed
    }

    private static func ms(_ date: Date) -> Int { Int(date.timeIntervalSince1970 * 1000) }

    /// The screen follows the request: result or failure as soon as the server has answered.
    private func follow() {
        guard page == .sending, !handingOver else { return }
        let value = voice.local
        guard value.request == nil else { return }
        if value.failure != nil { page = .failed } else if case .on = voice.summary { page = .saved }
    }

    /// Reading stopwatch; the server is polled every 3 s during sending.
    private func watch(_ page: Page) async {
        switch page {
        case .start:
            while !Task.isCancelled, self.page == .start {
                if readiness.canStart, voice.canSend, voice.local.failure == nil { voice.agree(); startReading() }
                try? await Task.sleep(for: .milliseconds(500))
            }
        case .reading:
            while !Task.isCancelled, self.page == .reading {
                tick = Date()
                ticks += 1
                if hearing { voiced += 1 }
                // Text finished: stop without waiting for the full minute.
                if let timer, timer.mustStop(at: tick) || timer.elapsed(at: tick) >= Karaoke.seconds + 2 { await finishReading(); return }
                #if DEBUG
                if voice.isSample, DebugOptions.value(after: "-voiceDrop") == "yes", (timer?.elapsed(at: tick) ?? 0) >= 5 {
                    return abandonReading(.disconnected)
                }
                #endif
                if !voice.isSample, bracelet.link != .ready { return abandonReading(.disconnected) }
                try? await Task.sleep(for: .milliseconds(200))
            }
        case .sending:
            while !Task.isCancelled, self.page == .sending {
                if !handingOver { await voice.sync() }
                follow()
                tick = Date()
                try? await Task.sleep(for: .seconds(3 / speed))
            }
        default:
            break
        }
    }
}

/// The large text scrolls continuously and gets coloured at the reading pace.
private struct Karaoke: View {
    /// The whole text is coloured at that moment; recording stops just after.
    static let seconds = 41.0
    /// The time to get started.
    static let leadSeconds = 2.0
    let text: String
    let elapsed: TimeInterval
    @State private var height: CGFloat = 0

    private var progress: Double {
        min(max((elapsed - Self.leadSeconds) / (Self.seconds - Self.leadSeconds), 0), 1)
    }

    private var coloured: AttributedString {
        let paragraphs = text.components(separatedBy: "\n\n").map { $0.split(separator: " ") }
        // In proportion to the letters, for a steady rhythm.
        let target = progress * Double(paragraphs.joined().reduce(0) { $0 + $1.count + 1 })
        var out = AttributedString(), sum = 0.0
        for (i, words) in paragraphs.enumerated() {
            if i > 0 { out += AttributedString("\n\n") }
            for word in words {
                var piece = AttributedString(word + " ")
                piece.foregroundColor = sum < target ? Wha.accent : Color.white.opacity(0.45)
                sum += Double(word.count + 1)
                out += piece
            }
        }
        return out
    }

    var body: some View {
        GeometryReader { geo in
            // The current line stays in the first third.
            let shift = min(max(height * progress - geo.size.height * 0.28, 0), max(height - geo.size.height * 0.6, 0))
            Text(coloured).font(Wha.font(37, 600, relativeTo: .title1)).lineSpacing(8)
                .fixedSize(horizontal: false, vertical: true)
                .background(GeometryReader { t in Color.clear.onAppear { height = t.size.height } })
                .offset(y: -shift)
                .animation(.linear(duration: 0.25), value: elapsed)
                .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
        }
        .frame(height: 520)
        .clipped()
        // No fade at the top: the first line must stay whole, away from the progress bar.
        .mask(LinearGradient(stops: [.init(color: .black, location: 0),
                                     .init(color: .black, location: 0.7), .init(color: .clear, location: 1)],
                             startPoint: .top, endPoint: .bottom))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text).accessibilityIdentifier("voiceText")
    }
}
