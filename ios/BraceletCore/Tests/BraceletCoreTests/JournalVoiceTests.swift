import XCTest
@testable import BraceletCore

final class JournalCredentialTests: XCTestCase {
    private func choose(_ account: String?, developer: Bool = false, compiled: String = "built", demo: Bool = false) -> String {
        JournalCredential.choose(account: account, developer: developer, compiled: compiled, demo: demo)
    }

    func testAnAccountThatIsNotDeveloperUsesItsOwnToken() {
        XCTAssertEqual(choose("token"), "token")
        XCTAssertEqual(choose("token", compiled: ""), "token")
    }

    func testDeveloperAndSignedOutUseTheCompiledKey() {
        XCTAssertEqual(choose("token", developer: true), "built")
        XCTAssertEqual(choose(nil), "built")
        XCTAssertEqual(choose(""), "built")
    }

    func testWithoutCompiledKey() {
        XCTAssertEqual(choose("token", developer: true, compiled: ""), "token")
        XCTAssertEqual(choose("token", developer: true, compiled: "$(BRACELET_READ_TOKEN)"), "token")
        XCTAssertEqual(choose(nil, compiled: ""), "")
    }

    func testDemoSendsNothing() {
        XCTAssertEqual(choose("token", demo: true), "")
        XCTAssertEqual(choose(nil, developer: true, demo: true), "")
    }
}

// MARK: - Voice: reading into the band, consent, upload, erasure

final class VoiceReadingTests: XCTestCase {
    func testTheTextFollowsTheLanguageAndIsTheDecidedOne() {
        XCTAssertTrue(VoiceReading.text(language: "en").hasPrefix("Here is how to use wha"))
        XCTAssertTrue(VoiceReading.text(language: nil).hasPrefix("Here is how"))
        XCTAssertTrue(VoiceReading.text(language: "fr-FR").hasPrefix("Here is how"))
        XCTAssertEqual(VoiceReading.textVersion, "2026-12-06")
        // About one minute of reading at the wrist (automatic stop at 60 s).
        XCTAssertTrue((80...140).contains(VoiceReading.english.split(separator: " ").count))
    }

    func testDoneIsActiveAfterThirtySecondsAndTheReadingStopsAtSixty() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let timer = ReadingTimer(start: start)
        XCTAssertFalse(timer.canFinish(at: start.addingTimeInterval(29.9)))
        XCTAssertTrue(timer.canFinish(at: start.addingTimeInterval(30)))
        XCTAssertFalse(timer.mustStop(at: start.addingTimeInterval(59.9)))
        XCTAssertTrue(timer.mustStop(at: start.addingTimeInterval(60)))
        XCTAssertEqual(timer.elapsed(at: start.addingTimeInterval(-5)), 0)
        XCTAssertEqual(ReadingTimer.clock(23.9), "0:23")
        XCTAssertEqual(ReadingTimer.clock(60), "1:00")
        XCTAssertTrue(ReadingTimer(start: start, speed: 40).canFinish(at: start.addingTimeInterval(0.8)))
    }

    func testReadinessBeforeReading() {
        func check(connected: Bool = true, charging: Bool = false, paused: Bool = false, backlog: Double = 0,
                   ambient: Double? = 35) -> VoiceReadiness {
            VoiceReadiness.evaluate(connected: connected, charging: charging, paused: paused, backlogSeconds: backlog,
                                    catchUpRate: 3, ambientDecibels: ambient)
        }
        XCTAssertEqual(check(), .ready)
        XCTAssertEqual(check(ambient: nil), .ready)
        XCTAssertEqual(check(connected: false), .notConnected)
        XCTAssertEqual(check(connected: false, charging: true), .notConnected)
        XCTAssertEqual(check(charging: true), .onCharger)
        XCTAssertEqual(check(paused: true), .paused)
        XCTAssertEqual(check(backlog: 9.9), .ready)
        XCTAssertEqual(check(backlog: 10), .catchingUp(minutes: 1))
        XCTAssertEqual(check(backlog: 720), .catchingUp(minutes: 4))
        XCTAssertEqual(check(ambient: 60), .noisy)
        XCTAssertEqual(VoiceReadiness.ready.line, "Band ready")
        XCTAssertEqual(VoiceReadiness.catchingUp(minutes: 4).line, "Band is still sending earlier audio: about 4 min left")
        XCTAssertTrue(VoiceReadiness.noisy.canStart)
        XCTAssertFalse(VoiceReadiness.paused.canStart)
        XCTAssertFalse(VoiceReadiness.catchingUp(minutes: 2).canStart)
    }

    func testTheLevelTellsWhetherTheBandHearsAVoice() {
        let quiet = SoundLevel(level: -70, floor: -72, threshold: -60)
        let voice = SoundLevel(level: -50, floor: -72, threshold: -60)
        XCTAssertFalse(VoiceLevel.hearing([quiet, quiet, quiet]))
        XCTAssertTrue(VoiceLevel.hearing([quiet, voice, quiet]))
        XCTAssertFalse(VoiceLevel.hearing([]))
        XCTAssertEqual(VoiceLevel.ambient([quiet]) ?? 0, 30, accuracy: 0.001)
    }

    func testSegmentsOfTheReadingWindowOldestFirst() {
        let spans = [SegmentSpan(name: "c", from: 120_000, to: 180_000), SegmentSpan(name: "a", from: 0, to: 59_000),
                     SegmentSpan(name: "b", from: 60_000, to: 119_000), SegmentSpan(name: "d", from: 200_000, to: 260_000)]
        XCTAssertEqual(SegmentSpan.covering(spans, from: 70_000, to: 130_000), ["b", "c"])
        XCTAssertEqual(SegmentSpan.covering(spans, from: 61_000, to: 62_000), ["b"])
        XCTAssertEqual(SegmentSpan.covering(spans, from: 300_000, to: 360_000), [])
    }

    func testFailureTextsAndActionsAreTheDecidedOnes() {
        XCTAssertEqual(VoiceFailure(reason: "too_short").message, "Not enough speech. Read the whole text, at your normal pace.")
        XCTAssertEqual(VoiceFailure(reason: "too_noisy").message, "Too much noise to make a voice print. Try somewhere quieter.")
        XCTAssertEqual(VoiceFailure(reason: "several_voices").message, "Another voice was heard. Read again when you are alone.")
        XCTAssertEqual(VoiceFailure(reason: "music").message, "Music was playing. Pause it and read again.")
        XCTAssertEqual(VoiceFailure(reason: "gaps").message, "Part of the recording is missing.")
        XCTAssertEqual(VoiceFailure(reason: "failed"), .failed)
        XCTAssertEqual(VoiceFailure(reason: nil), .failed)
        XCTAssertEqual(VoiceFailure(reason: "something new"), .failed)
        XCTAssertEqual(VoiceFailure.lost.message, "The reading could not be sent. Please read again.")
        XCTAssertEqual(VoiceFailure.disconnected.message, "Your band disconnected. The reading was not completed.")
        XCTAssertEqual(VoiceFailure.disconnected.action, "Try again")
        XCTAssertEqual(VoiceFailure.off.message, "Voice labels are off.")
        XCTAssertEqual(VoiceFailure.off.action, "Turn on")
        XCTAssertEqual(VoiceFailure.music.action, "Read again")
    }
}

/// Fake server: answers calls and records what it received.
final class FakeVoiceServer: @unchecked Sendable {
    var calls: [String] = []
    var consent = false
    var uploads: [String: VoiceUpload] = [:]
    var network = true
    var enrolStatus: VoiceCall<Bool> = .ok(true)
    var states: [VoiceServerState] = [VoiceServerState(state: .waiting)]
    private let lock = NSLock()

    private func note(_ call: String) { lock.lock(); calls.append(call); lock.unlock() }

    var routes: VoiceRoutes {
        VoiceRoutes(
            delete: { [self] in
                note("delete"); return network ? .ok(true) : .unreachable
            },
            consent: { [self] granted in
                note("consent:\(granted)")
                guard network else { return .unreachable }
                consent = granted
                return .ok(true)
            },
            upload: { [self] name in
                note("upload:\(name)")
                return network ? uploads[name] ?? .sent : .later
            },
            enrol: { [self] request in
                note("enrol:\(request.id)")
                guard network else { return .unreachable }
                return consent ? enrolStatus : .conflict
            },
            status: { [self] in
                note("status")
                guard network else { return .unreachable }
                return .ok(states.count > 1 ? states.removeFirst() : states[0])
            })
    }
}

final class VoiceFolderTests: XCTestCase {
    private var folder: VoiceFolder!
    private var server: FakeVoiceServer!
    private let startMs = 1_800_000_000_000

    override func setUp() {
        folder = VoiceFolder(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        server = FakeVoiceServer()
    }

    override func tearDown() { folder.removeAll() }

    private func request(_ names: [String] = ["a.seg", "b.seg"]) -> VoiceRequest {
        VoiceRequest(id: "r1", startMs: startMs, endMs: startMs + 45_000, segments: names, createdMs: startMs + 50_000)
    }

    private var now: Date { Date(timeIntervalSince1970: Double(startMs) / 1000 + 120) }

    func testNothingIsAskedOrSentWithoutAnAgreement() async {
        XCTAssertEqual(folder.summary(), .off)
        XCTAssertFalse(folder.local.agreed)
        folder.decline()
        XCTAssertEqual(folder.summary(), .off)
        XCTAssertTrue(folder.local.declined)
        await folder.sync(server.routes, now: now)
        XCTAssertEqual(server.calls, [])
    }

    func testAgreementIsNeverPreCheckedAndNoThanksHasNoConsequence() {
        let blank = VoiceLocal()
        XCTAssertFalse(blank.agreed)
        XCTAssertNil(blank.consentOwed)
        folder.decline()
        XCTAssertNil(folder.local.consentOwed)
        XCTAssertNil(folder.local.request)
        folder.agree()
        XCTAssertTrue(folder.local.agreed)
        XCTAssertFalse(folder.local.declined)
        XCTAssertEqual(folder.summary(), .notSet)
    }

    func testConsentThenSegmentsOldestFirstThenEnrolThenResult() async {
        folder.agree()
        folder.begin(request())
        server.states = [VoiceServerState(state: .waiting), VoiceServerState(state: .ready, textVersion: "2026-12-06",
                                                                             enrolledAt: "2027-01-15T10:00:00Z")]
        await folder.sync(server.routes, now: now)
        XCTAssertEqual(server.calls, ["consent:true", "upload:a.seg", "upload:b.seg", "enrol:r1", "status"])
        XCTAssertEqual(folder.summary(), .checking)
        XCTAssertTrue(folder.local.request?.enrolSent == true)
        await folder.sync(server.routes, now: now)
        XCTAssertEqual(server.calls.suffix(1), ["status"])
        XCTAssertNil(folder.local.request)
        if case .on(let since) = folder.summary() { XCTAssertNotNil(since) } else { XCTFail("expected On") }
        XCTAssertNil(folder.local.failure)
    }

    func testEnrolIsNotSentTwice() async {
        folder.agree()
        folder.begin(request(["a.seg"]))
        await folder.sync(server.routes, now: now)
        await folder.sync(server.routes, now: now)
        XCTAssertEqual(server.calls.filter { $0.hasPrefix("enrol") }.count, 1)
        XCTAssertEqual(server.calls.filter { $0.hasPrefix("upload") }.count, 1)
    }

    func testOfflineKeepsTheReadingAndResumesWhereItStopped() async {
        folder.agree()
        folder.begin(request())
        server.network = false
        await folder.sync(server.routes, now: now)
        XCTAssertEqual(folder.summary(online: false), .waitingToSend)
        XCTAssertEqual(folder.waitingText, "Waiting for your server")
        XCTAssertNotNil(folder.local.request)
        XCTAssertEqual(folder.local.consentOwed, true)
        server.network = true
        server.uploads["b.seg"] = .later
        server.calls = []
        await folder.sync(server.routes, now: now)
        XCTAssertEqual(server.calls, ["consent:true", "upload:a.seg", "upload:b.seg"])
        XCTAssertEqual(folder.local.request?.uploaded, ["a.seg"])
        server.uploads["b.seg"] = .sent
        server.calls = []
        await folder.sync(server.routes, now: now)
        XCTAssertEqual(server.calls, ["upload:b.seg", "enrol:r1", "status"])
    }

    func testTheAppKilledMidwayStillResumes() async {
        folder.agree()
        folder.begin(request())
        server.uploads["b.seg"] = .later
        await folder.sync(server.routes, now: now)
        // New process: same folder, new object.
        let reopened = VoiceFolder(directory: folder.directory)
        server.uploads["b.seg"] = .sent
        await reopened.sync(server.routes, now: now)
        XCTAssertTrue(reopened.local.request?.enrolSent == true)
    }

    func testLostSegmentsOrSevenDaysEndWithTheLostMessage() async {
        folder.agree()
        folder.begin(request())
        server.uploads["a.seg"] = .missing
        await folder.sync(server.routes, now: now)
        XCTAssertEqual(folder.local.failure, .lost)
        XCTAssertNil(folder.local.request)
        server.calls = []
        folder.begin(request())
        server.uploads["a.seg"] = .sent
        await folder.sync(server.routes, now: now.addingTimeInterval(8 * 86400))
        XCTAssertEqual(folder.local.failure, .lost)
        XCTAssertEqual(server.calls.filter { $0.hasPrefix("upload") }, [])
    }

    func testMusicRefusesTheReadingInsteadOfWaiting() async {
        folder.agree()
        folder.begin(request())
        server.uploads["a.seg"] = .music
        await folder.sync(server.routes, now: now)
        XCTAssertEqual(folder.local.failure, .music)
        XCTAssertFalse(server.calls.contains { $0.hasPrefix("enrol") })
    }

    func testServerVerdictsBecomeFailures() async {
        for (reason, failure) in [("too_short", VoiceFailure.tooShort), ("too_noisy", .tooNoisy), ("several_voices", .severalVoices),
                                  ("music", .music), ("gaps", .gaps), ("failed", .failed)] {
            folder.agree()
            folder.begin(request(["a.seg"]))
            server.states = [VoiceServerState(state: .failed, reason: reason)]
            await folder.sync(server.routes, now: now)
            XCTAssertEqual(folder.local.failure, failure, reason)
            XCTAssertNil(folder.local.request)
        }
    }

    func testAnEarlierPrintDoesNotAnswerForTheNewReading() async {
        folder.agree()
        folder.update { $0.server = VoiceServerState(state: .ready, enrolledAt: "2026-12-06T09:00:00Z") }
        folder.begin(request(["a.seg"]))
        server.states = [VoiceServerState(state: .ready, enrolledAt: "2026-12-06T09:00:00Z")]
        await folder.sync(server.routes, now: now)
        XCTAssertNotNil(folder.local.request, "the old print stays active but the new reading is still pending")
        XCTAssertEqual(folder.summary(), .checking)
        server.states = [VoiceServerState(state: .ready, enrolledAt: "2027-01-15T09:00:00Z")]
        await folder.sync(server.routes, now: now)
        XCTAssertNil(folder.local.request)
    }

    func testNoConsentOnTheServerShowsVoiceLabelsAreOff() async {
        folder.agree()
        folder.update { $0.consentOwed = nil }   // the server does not have it (withdrawn elsewhere)
        folder.begin(request(["a.seg"]))
        await folder.sync(server.routes, now: now)
        XCTAssertEqual(folder.local.failure, .off)
        XCTAssertFalse(folder.local.agreed)
        XCTAssertEqual(folder.summary(), .off)
    }

    func testDeletionGoesFirstAndStaysOwedUntilTheServerConfirms() async {
        folder.agree()
        folder.update { $0.server = VoiceServerState(state: .ready, enrolledAt: "2026-12-06T09:00:00Z") }
        folder.begin(request())
        folder.requestDeletion()
        XCTAssertEqual(folder.summary(), .deleting)
        XCTAssertNil(folder.local.request)
        XCTAssertFalse(folder.local.agreed)
        server.network = false
        await folder.sync(server.routes, now: now)
        XCTAssertEqual(server.calls, ["delete"])
        XCTAssertEqual(folder.summary(), .deleting)
        server.network = true
        server.calls = []
        await folder.sync(server.routes, now: now)
        XCTAssertEqual(server.calls, ["delete"])
        XCTAssertEqual(folder.summary(), .off)
        XCTAssertNil(folder.local.server)
    }

    func testTurningOffWithdrawsTheConsentOnTheServer() async {
        folder.agree()
        await folder.sync(server.routes, now: now)
        XCTAssertTrue(server.consent)
        folder.withdraw()
        await folder.sync(server.routes, now: now)
        XCTAssertFalse(server.consent)
        XCTAssertEqual(folder.summary(), .off)
    }

    func testSignOutDropsAPendingReadingButKeepsAnOwedDeletion() {
        folder.agree()
        folder.begin(request())
        folder.discardReading()
        XCTAssertNil(folder.local.request)
        folder.requestDeletion()
        folder.begin(request())
        folder.discardReading()
        XCTAssertTrue(folder.local.deletionOwed)
        XCTAssertNil(folder.local.request)
    }

    func testOneFolderPerAccount() {
        XCTAssertEqual(VoiceFolder.name(owner: ""), "phone")
        XCTAssertNotEqual(VoiceFolder.name(owner: "a@example.com"), VoiceFolder.name(owner: "b@example.com"))
        XCTAssertFalse(VoiceFolder.name(owner: "a@example.com").contains("@"))
    }
}

/// Responses simulated at URLSession level: paths, methods, bodies and reply parsing.
final class VoiceClientTests: XCTestCase {
    final class Stub: URLProtocol {
        nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, Data))?
        nonisolated(unsafe) static var seen: [URLRequest] = []
        nonisolated(unsafe) static var bodies: [Data] = []
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            Self.seen.append(request)
            var body = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: 4096); if n <= 0 { break }; body.append(buffer, count: n) }
                stream.close()
            }
            Self.bodies.append(body)
            let (status, data) = Self.handler?(request) ?? (503, Data())
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!,
                                cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    private func client() -> VoiceClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Stub.self]
        Stub.seen = []
        Stub.bodies = []
        return VoiceClient(session: URLSession(configuration: configuration))
    }

    private func json(_ data: Data) -> [String: Any] { (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:] }

    func testRoutesMethodsAndBodiesFollowTheContract() async {
        let client = client()
        Stub.handler = { _ in (200, Data(#"{"deleted":true}"#.utf8)) }
        _ = await client.consent(granted: true, token: "t")
        let consent = Stub.seen[0]
        XCTAssertEqual(consent.url?.absoluteString, "https://example.com/bracelet/api/voice/consent")
        XCTAssertEqual(consent.httpMethod, "POST")
        XCTAssertEqual(consent.value(forHTTPHeaderField: "Authorization"), "Bearer t")
        let body = json(Stub.bodies[0])
        XCTAssertEqual(body["scope"] as? String, "enrol")
        XCTAssertEqual(body["text_version"] as? String, "2026-12-06")
        XCTAssertEqual(body["granted"] as? Bool, true)
        _ = await client.enrol(VoiceRequest(id: "x", startMs: 10, endMs: 20, segments: ["s"], createdMs: 0), token: "t")
        XCTAssertEqual(Stub.seen[1].url?.path, "/bracelet/api/voice/enrol")
        let enrol = json(Stub.bodies[1])
        XCTAssertEqual(enrol["id"] as? String, "x")
        XCTAssertEqual(enrol["start_ms"] as? Int, 10)
        XCTAssertEqual(enrol["end_ms"] as? Int, 20)
        XCTAssertNil(enrol["segments"], "the contract takes a window, not segment names")
        let deleted = await client.delete(token: "t")
        XCTAssertEqual(deleted, .ok(true))
        XCTAssertEqual(Stub.seen[2].url?.path, "/bracelet/api/voice/delete")
        XCTAssertEqual(Stub.seen[2].httpMethod, "POST")
        _ = await client.status(token: "t")
        XCTAssertEqual(Stub.seen[3].url?.path, "/bracelet/api/voice")
        XCTAssertEqual(Stub.seen[3].httpMethod, "GET")
        // The old per-sentence route is no longer used.
        XCTAssertFalse(Stub.seen.contains { $0.httpMethod == "PUT" })
    }

    func testRepliesAreReadStrictly() async {
        let client = client()
        Stub.handler = { _ in (200, Data(#"{"state":"ready","text_version":"2026-12-06","enrolled_at":"2027-01-02T10:00:00Z","sentences_labelled":12}"#.utf8)) }
        let ready = await client.status(token: "t")
        XCTAssertEqual(ready, .ok(VoiceServerState(state: .ready, textVersion: "2026-12-06", enrolledAt: "2027-01-02T10:00:00Z", sentencesLabelled: 12)))
        Stub.handler = { _ in (200, Data(#"{"state":"failed","reason":"too_short","text_version":"2026-12-06"}"#.utf8)) }
        if case .ok(let state) = await client.status(token: "t") { XCTAssertEqual(VoiceFailure(reason: state.reason), .tooShort) } else { XCTFail() }
        Stub.handler = { _ in (409, Data()) }
        let refused = await client.enrol(VoiceRequest(startMs: 0, endMs: 1, segments: [], createdMs: 0), token: "t")
        XCTAssertEqual(refused, .conflict)
        Stub.handler = { _ in (503, Data()) }
        let down = await client.status(token: "t")
        XCTAssertEqual(down, .unreachable)
        Stub.handler = { _ in (200, Data(#"{"deleted":false}"#.utf8)) }
        let notDeleted = await client.delete(token: "t")
        XCTAssertEqual(notDeleted, .unreachable, "a deletion is confirmed only by deleted:true")
        Stub.handler = { _ in (200, Data("not json".utf8)) }
        let garbled = await client.status(token: "t")
        XCTAssertEqual(garbled, .unreachable)
    }

    func testTheEnrolmentWindowReachesTheServerEndToEnd() async {
        let client = client()
        Stub.handler = { _ in (202, Data(#"{"ok":true}"#.utf8)) }
        let folder = VoiceFolder(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { folder.removeAll() }
        folder.agree()
        folder.begin(VoiceRequest(id: "r9", startMs: 1_800_000_000_000, endMs: 1_800_000_045_000, segments: [], createdMs: 1_800_000_050_000))
        let routes = VoiceRoutes(client: client, token: "t", upload: { _ in .sent })
        await folder.sync(routes, now: Date(timeIntervalSince1970: 1_800_000_100))
        XCTAssertEqual(Stub.seen.map(\.url?.path), ["/bracelet/api/voice/consent", "/bracelet/api/voice/enrol", "/bracelet/api/voice"])
    }
}

final class WaveFileTests: XCTestCase {
    func testTheWaveFileTheServerAccepts() {
        let wav = WAVWriter.data(samples: [Int16](repeating: 0, count: 32000))
        XCTAssertEqual(wav.prefix(4), Data("RIFF".utf8))
        XCTAssertEqual(wav.subdata(in: 8..<12), Data("WAVE".utf8))
        XCTAssertEqual(wav.count, 64044)
    }
}
