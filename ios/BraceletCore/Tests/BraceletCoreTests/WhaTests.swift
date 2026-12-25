import XCTest
@testable import BraceletCore

final class WhaTests: XCTestCase {
    let zone = TimeZone(identifier: "Europe/Paris")!
    func date(_ s: String) -> Date {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = zone; f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.date(from: s)!
    }

    func testScryptRFC7914() {
        let out = WhaKey.scrypt(password: Data("password".utf8), salt: Data("NaCl".utf8), n: 1024, r: 8, p: 16, length: 64)
        XCTAssertTrue(out.hexString.hasPrefix("fdbabe1c9d3472007856e7190d01e9fe7c6ad7cbc8237830e77376634b3731622eaf30d92e22a3886ff109279d9830da"))
    }

    // Vectors produced by the desktop app's code (Node).
    func testKeyMatchesDesktop() {
        let a = WhaKey.derive(password: "correct horse battery", saltHex: "00112233445566778899aabbccddeeff")!
        XCTAssertEqual(a.auth, "843856dc8f32234ac3cd711f0fc589b78e7511218a59ad4f12a04467b8e08185")
        XCTAssertEqual(a.key.hexString, "e01e47deb659caa83525be9c657db93a7b87098b897d4d2382598f96ea0ba4fd")
        let b = WhaKey.derive(password: "Pässword ﬁ 123!", saltHex: "ffeeddccbbaa99887766554433221100")!
        XCTAssertEqual(b.auth, "f02f681ac071db25e7b53017786d47567dc111894fe524fbede1a91c92a4250d")
        XCTAssertNil(WhaKey.derive(password: "x", saltHex: "zz"))
        XCTAssertEqual(WhaKey.newSalt().count, 32)
    }

    func testEmailRules() {
        XCTAssertTrue(AccountClient.isValid(email: "  A.b@Example.COM "))
        XCTAssertFalse(AccountClient.isValid(email: "a@b"))
        XCTAssertFalse(AccountClient.isValid(email: "a b@c.co"))
    }

    /// Against the real service, run locally by tools/test_account.sh.
    func testAccountAgainstLocalService() async throws {
        guard let base = ProcessInfo.processInfo.environment["WHA_TEST_SYNC"].flatMap(URL.init) else { throw XCTSkip("service not running") }
        let client = AccountClient(base: base)
        let email = "t+\(UUID().uuidString.prefix(8))@example.com", password = "a long test password"
        await assertFails(.wrongInvite) { _ = try await client.signUp(email: email, password: password, invite: "no", device: "test") }
        let token = try await client.signUp(email: email, password: password, invite: "test-invite", device: "test")
        let seen = try await client.email(token: token)
        XCTAssertEqual(seen, email.lowercased())
        await assertFails(.alreadyExists) { _ = try await client.signUp(email: email, password: password, invite: "test-invite", device: "test") }
        await assertFails(.wrongCredentials) { _ = try await client.signIn(email: email, password: "another password", device: "test") }
        let second = try await client.signIn(email: email, password: password, device: "test")
        // The test service has no key: it refuses without sending anything.
        await assertFails(.server(503)) { try await client.emailDownloadLink(token: second) }
        let developer = try await client.isDeveloper(token: second)
        XCTAssertFalse(developer)
        try await client.contact(message: " Hello ", email: email, token: second, device: "test", app: "test")
        try await client.contact(message: "Old session", email: email, token: "expired", device: "test", app: "test")
        try await client.contact(message: "No account", email: "", token: nil, device: "test", app: "test")
        await assertFails(.invalidInput) { try await client.contact(message: "  ", email: "", token: nil, device: "t", app: "t") }
        try await client.signOut(token: token)
        await assertFails(.wrongCredentials) { _ = try await client.email(token: token) }
        try await client.deleteAccount(token: second)
        await assertFails(.wrongCredentials) { _ = try await client.signIn(email: email, password: password, device: "test") }
    }

    func testAccountOfflineAndShortPassword() async {
        let client = AccountClient(base: URL(string: "http://127.0.0.1:1")!)
        await assertFails(.offline) { try await client.contact(message: "x", email: "", token: nil, device: "t", app: "t") }
        await assertFails(.offline) { _ = try await client.signIn(email: "a@b.co", password: "x", device: "t") }
        await assertFails(.invalidInput) { _ = try await client.signUp(email: "a@b.co", password: "short", invite: "", device: "t") }
    }

    private func assertFails(_ expected: AccountError, _ body: () async throws -> Void, line: UInt = #line) async {
        do { try await body(); XCTFail("should have failed", line: line) }
        catch { XCTAssertEqual(error as? AccountError, expected, line: line) }
    }

    func testSpans() {
        XCTAssertEqual(WhaText.span(90 * 60), "1 h 30")
        XCTAssertEqual(WhaText.span(9 * 3600), "9 h")
        XCTAssertEqual(WhaText.span(24 * 60), "24 min")
        XCTAssertEqual(WhaText.worn(9 * 3600 + 12 * 60), "9 h 12 min")
        XCTAssertEqual(WhaText.minutesLeft(until: Date(timeIntervalSince1970: 1441), now: Date(timeIntervalSince1970: 0)), 25)
    }

    func testConditionsOfBoard5() {
        let now = date("2026-12-05 14:00")
        var i = BandCondition.Input()
        func state() -> BandCondition { BandCondition.current(i, now: now) }
        XCTAssertEqual(state().title(now: now), "Listening")
        i.percent = 12; i.remaining = 5400
        XCTAssertEqual(state().title(now: now), "Listening · 12%")
        XCTAssertEqual(state().detail(), "Charge it soon.")
        i.online = false
        XCTAssertEqual(state().title(now: now), "Listening · phone offline")
        i.still = true
        XCTAssertEqual(state().title(now: now), "Resting · band is still")
        XCTAssertEqual(state().detail(), "Pick it up to resume.")
        i.musicHeld = true; i.musicDevice = "Kitchen speaker"
        XCTAssertEqual(state().title(now: now), "Paused for the music?")
        XCTAssertEqual(state().detail(), "Playing on Kitchen speaker.")
        i.charging = true; i.percent = 54
        XCTAssertEqual(state().title(now: now), "Charging · 54%")
        i.connected = false; i.lastSeen = date("2026-12-05 14:12")
        XCTAssertEqual(state().title(now: now), "Band not connected")
        XCTAssertEqual(state().detail(zone: zone), "Last seen at 14:12.")
        i.pauseUntil = now.addingTimeInterval(24 * 60)
        XCTAssertEqual(state().title(now: now), "Paused · 24 min left")
        i.pauseUntil = now.addingTimeInterval(-1)
        XCTAssertEqual(state(), .notConnected(lastSeen: i.lastSeen))
        i.bluetoothOn = false
        XCTAssertEqual(state(), .bluetoothOff)
        i.paired = false
        XCTAssertEqual(state(), .notPaired)
    }

    func testStoppedAndFull() {
        var i = BandCondition.Input()
        i.wantsRecording = false
        XCTAssertEqual(BandCondition.current(i, now: Date()), .stopped)
        i.wantsRecording = true; i.storageFull = true
        XCTAssertEqual(BandCondition.current(i, now: Date()), .full)
    }

    func testTodos() {
        let list = Todo.list(day: "2026-12-05", tasks: ["Send the photos", " send the photos ", "", "Quote"], hidden: [])
        XCTAssertEqual(list.map(\.text), ["Send the photos", "Quote"])
        XCTAssertEqual(Todo.list(day: "2026-12-05", tasks: ["Quote"], hidden: [list[1].id]), [])
        let defaults = UserDefaults(suiteName: "wha-test-\(UUID())")!
        let memory = TodoMemory(defaults: defaults)
        memory.hide("a"); memory.hide("a"); memory.hide("b")
        XCTAssertEqual(memory.hidden, ["a", "b"])
        memory.restore("a")
        XCTAssertEqual(memory.hidden, ["b"])
        memory.clear()
        XCTAssertTrue(memory.hidden.isEmpty)
    }

    func testPeriodsAndDays() {
        let times = ["19:30", "08:30", "13:00", "10:00"].map { date("2026-12-05 " + $0) }
        let groups = DayPeriod.group(times, zone: zone) { $0 }
        XCTAssertEqual(groups.map(\.period), [.morning, .afternoon, .evening])
        XCTAssertEqual(groups[0].items.map { WhaText.clock($0, zone: zone) }, ["08:30", "10:00"])
        let days = DayStrip.days(today: date("2026-12-05 00:10"), past: 6, future: 2, zone: zone)
        XCTAssertEqual(days.map { WhaText.dayNumber($0, zone: zone) }, ["29", "30", "1", "2", "3", "4", "5", "6", "7"])
        XCTAssertEqual(WhaText.shortWeekday(days[1], zone: zone), "Mon")
    }

    func testDayStripCoversAYearEachWay() {
        let today = date("2026-12-05 23:50")
        let days = DayStrip.days(today: today, past: 365, future: 365, zone: zone)
        XCTAssertEqual(days.count, 731)
        XCTAssertEqual(days[365], date("2026-12-05 12:00"))
        XCTAssertEqual(days.first, date("2025-12-05 12:00"))
        XCTAssertEqual(days.last, date("2027-12-05 12:00"))
        // No day skipped or doubled at daylight-saving changes.
        XCTAssertEqual(Set(days.map { WhaText.spokenDay($0, zone: zone) + WhaText.month($0, today: .distantPast, zone: zone) }).count, 731)
        XCTAssertTrue(days.allSatisfy { WhaText.clock($0, zone: zone) == "12:00" })
        XCTAssertEqual(WhaText.month(days[365], today: today, zone: zone), "December")
        XCTAssertEqual(WhaText.month(days[730], today: today, zone: zone), "December 2027")
    }

    func testStreak() {
        let today = date("2026-12-05 09:00")
        let active: Set<String> = ["2026-12-04", "2026-12-03", "2026-12-02", "2026-11-20", "2026-11-19", "2026-11-18", "2026-11-17", "2026-11-16"]
        XCTAssertEqual(Streak.of(active: active, today: today, zone: zone), Streak(current: 3, best: 5))
        XCTAssertEqual(Streak.of(active: active.union(["2026-12-05"]), today: today, zone: zone), Streak(current: 4, best: 5))
        XCTAssertEqual(Streak.of(active: ["2026-12-03"], today: today, zone: zone).current, 0)
        XCTAssertEqual(Streak.of(active: [], today: today, zone: zone), Streak(current: 0, best: 0))
        // Clock change: days stay consecutive.
        XCTAssertEqual(Streak.of(active: ["2026-10-24", "2026-10-25", "2026-10-26"], today: date("2026-10-26 12:00"), zone: zone).current, 3)
        let week = Streak.week(of: today, zone: zone)
        XCTAssertEqual(week.map(\.key).first, "2026-11-30")
        XCTAssertEqual(week.map(\.key).last, "2026-12-06")
        XCTAssertEqual(Streak.axisHours(maxSeconds: 7200), 3)
        XCTAssertEqual(Streak.axisHours(maxSeconds: 4.2 * 3600), 5)
    }

    func testNoticesOfBoard6() {
        let t = date("2026-12-05 14:42")
        XCTAssertEqual(WhaNotice.paused(until: t).title, "Recording paused")
        XCTAssertEqual(WhaNotice.paused(until: t).body(zone: zone), "Starts again at 14:42.")
        XCTAssertEqual(WhaNotice.momentQueued.title, "Task not sent: no internet")
        XCTAssertEqual(WhaNotice.bluetoothOff.body(), "Your band can’t connect.")
        XCTAssertEqual(WhaNotice.disconnected.body(), "Bring it closer to your phone.")
        XCTAssertEqual(WhaNotice.lowBattery(percent: 14).title, "Band battery low: 14%")
    }

    func testLowBatteryOncePerDischarge() {
        var latch = LowBatteryLatch()
        XCTAssertFalse(latch.note(percent: 40, onPower: false))
        XCTAssertTrue(latch.note(percent: 14, onPower: false))
        XCTAssertFalse(latch.note(percent: 12, onPower: false))
        XCTAssertFalse(latch.note(percent: 17, onPower: false))
        XCTAssertFalse(latch.note(percent: 13, onPower: false))
        XCTAssertFalse(latch.note(percent: nil, onPower: true))
        XCTAssertTrue(latch.note(percent: 10, onPower: false))
    }

    func testAppPause() {
        let now = Date()
        XCTAssertEqual(AppPause.seconds(extending: nil, now: now), 1800)
        XCTAssertEqual(AppPause.seconds(extending: now.addingTimeInterval(1440), now: now), 3240)
        XCTAssertEqual(AppPause.seconds(extending: now.addingTimeInterval(-60), now: now), 1800)
        XCTAssertEqual(AppPause.seconds(extending: now.addingTimeInterval(99999), now: now), 14400)
        XCTAssertEqual([UInt8](BraceletProtocol.command(.pause, session: 1800)), [10, 8, 7, 0, 0, 0, 0, 0, 0])
    }
}

final class KeepRecordingTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func next(recording: Bool, status: Bool = true, charging: Bool = false,
                      session: UInt32 = 1_799_999_000, current: UInt32 = 1_799_999_000, confirmed: Bool = true,
                      stopped: Bool = false) -> KeepRecording {
        KeepRecording.next(recording: recording, status: status, charging: charging, session: session,
                           current: current, confirmed: confirmed, stoppedByApp: stopped, now: now)
    }

    func testBoardSessionIsAdoptedFromStatusOnly() {
        XCTAssertEqual(next(recording: true), .nothing)
        XCTAssertEqual(next(recording: true, session: 1_799_999_900), .adopt(1_799_999_900))
        XCTAssertEqual(next(recording: true, status: false, session: 1_700_000_100), .nothing)
        XCTAssertEqual(next(recording: true, session: 0x8000_0007), .nothing)
        XCTAssertEqual(next(recording: true, stopped: true), .start(newSession: true))
    }

    func testABoardThatDoesNotRecordIsStartedWithoutAnyButton() {
        XCTAssertEqual(next(recording: false), .start(newSession: true))
        XCTAssertEqual(next(recording: false, current: 1_799_999_990, confirmed: false), .start(newSession: false))
        XCTAssertEqual(next(recording: false, current: 1_799_000_000, confirmed: false), .start(newSession: true))
        XCTAssertEqual(next(recording: false, charging: true), .nothing)
    }
}

final class PairingLostTests: XCTestCase {
    func testLostPairingWinsUntilConnected() {
        var i = BandCondition.Input()
        i.paired = true
        i.connected = false
        i.pairingLost = true
        XCTAssertEqual(BandCondition.current(i, now: Date()), .pairingLost)
        i.connected = true
        XCTAssertNotEqual(BandCondition.current(i, now: Date()), .pairingLost)
        i.paired = false
        XCTAssertEqual(BandCondition.current(i, now: Date()), .notPaired)
    }
}
