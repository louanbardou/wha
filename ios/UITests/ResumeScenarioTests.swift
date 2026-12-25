import XCTest

/// "Never stop": the scenarios, on the Simulator, with the simulated band (`-simBand`):
/// no real network is needed, no sound is played.
final class ResumeScenarioTests: XCTestCase {
    private var app: XCUIApplication!
    private var cmdPath = ""
    private var sent = 0
    private let dir = NSTemporaryDirectory() + "resume-scenarios"

    override func setUp() { continueAfterFailure = false }

    private func launch(fresh: Bool = true, file: String = "a") {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        cmdPath = dir + "/\(name.filter { $0.isLetter })-\(file).cmd"
        try? FileManager.default.removeItem(atPath: cmdPath)
        try? FileManager.default.removeItem(atPath: cmdPath + ".ack")
        FileManager.default.createFile(atPath: cmdPath, contents: Data())
        sent = 0
        app = XCUIApplication()
        app.launchArguments = ["-simBand", cmdPath, "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
    }

    @discardableResult
    private func sim(_ line: String) -> [String: Any] {
        let h = FileHandle(forWritingAtPath: cmdPath)!
        h.seekToEndOfFile(); h.write(Data((line + "\n").utf8)); try? h.close()
        sent += 1
        let end = Date().addingTimeInterval(20)
        while Date() < end {
            let a = ack()
            if (a["done"] as? Int ?? 0) >= sent { return a }
            Thread.sleep(forTimeInterval: 0.25)
        }
        XCTFail("command not processed : \(line)")
        return ack()
    }

    private func ack() -> [String: Any] {
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: cmdPath + ".ack")),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [:] }
        return o
    }

    private func until(_ what: String, _ timeout: TimeInterval = 15, _ ok: ([String: Any]) -> Bool) -> [String: Any] {
        let end = Date().addingTimeInterval(timeout)
        var a = ack()
        while Date() < end { a = ack(); if ok(a) { return a }; Thread.sleep(forTimeInterval: 0.3) }
        XCTFail("never reached : \(what) \(a)")
        return a
    }

    private func str(_ a: [String: Any], _ k: String) -> String { "\(a[k] ?? "")" }
    private func int(_ a: [String: Any], _ k: String) -> Int { a[k] as? Int ?? -1 }

    /// Simulated pairing, then sound: the normal state.
    private func pairedAndListening() {
        sim("connect")
        _ = until("listening") { str($0, "state") == "listening" && str($0, "link") == "ready" }
        sim("audio 100")
    }

    func testCharge() {
        launch()
        pairedAndListening()
        let starts = int(ack(), "startsSent")
        sim("usb 1"); sim("charging 1"); sim("state off")
        var a = until("charge noted") { str($0, "downtime").contains("charging*") }
        XCTAssertEqual(str(a, "intent"), "recording", "charging must not cancel the wish to record")
        XCTAssertEqual(int(a, "startsSent"), starts, "no START while charging")
        Thread.sleep(forTimeInterval: 11)
        sim("usb 0"); sim("charging 0")
        a = until("resume after unplugging") { str($0, "state") == "listening" && !str($0, "downtime").contains("*") }
        XCTAssertGreaterThan(int(a, "startsSent"), starts, "START sent by itself on unplugging")
        XCTAssertEqual(str(a, "intent"), "recording")
        XCTAssertTrue(str(a, "downtime").contains("charging"))
    }

    /// "Listening again" at every resume after a pause, whatever its cause.
    func testEveryResumeIsAnnounced() {
        launch()
        pairedAndListening()
        func announced() -> Int { str(ack(), "notices").components(separatedBy: "wha-resumed").count - 1 }
        sim("state paused 1800"); sim("state listening")
        XCTAssertEqual(announced(), 1, "second triple tap")
        sim("pause 1800"); sim("pause 0")
        XCTAssertEqual(announced(), 2, "resume from the app")
        sim("state paused 5"); sim("state listening")
        XCTAssertEqual(announced(), 3, "expiry")
        sim("state paused 1800"); sim("drop"); sim("state listening"); sim("connect")
        XCTAssertEqual(announced(), 4, "gesture made out of range")
        sim("state listening")
        XCTAssertEqual(announced(), 4, "nothing without a pause before")
    }

    func testOutOfRange() {
        launch()
        pairedAndListening()
        sim("drop")
        var a = until("out of range noted") { str($0, "downtime").contains("disconnected*") }
        XCTAssertEqual(str(a, "intent"), "recording")
        Thread.sleep(forTimeInterval: 11)
        sim("reconnect")
        a = until("return") { str($0, "link") == "ready" && !str($0, "downtime").contains("*") }
        XCTAssertEqual(str(a, "intent"), "recording")
        XCTAssertTrue(str(a, "downtime").contains("disconnected"))
        // Bluetooth switched off then on again.
        sim("btoff")
        _ = until("bluetooth noted") { str($0, "downtime").contains("bluetoothOff*") }
        Thread.sleep(forTimeInterval: 11)
        sim("bton"); sim("reconnect")
        a = until("bluetooth return") { str($0, "link") == "ready" && !str($0, "downtime").contains("*") }
        XCTAssertEqual(str(a, "intent"), "recording")
    }

    func testMemoryFull() {
        launch()
        pairedAndListening()
        let starts = int(ack(), "startsSent")
        sim("full 1")
        var a = until("memory full noted") { str($0, "downtime").contains("memoryFull*") }
        XCTAssertEqual(str(a, "intent"), "recording")
        XCTAssertEqual(int(a, "startsSent"), starts)
        XCTAssertEqual(int(a, "stopsSent"), 0, "no STOP: the band overwrites the oldest")
        sim("audio 50")
        a = ack()
        XCTAssertEqual(str(a, "state"), "listening")
        sim("full 0")
    }

    func testPhoneRestartKeepsTheWish() {
        launch()
        pairedAndListening()
        sim("wait 700")
        app.terminate()
        // No command: the app alone remembers it has to record and notes the gap.
        // No command: the app alone remembers it has to record and notes the gap.
        let a = until("remembered after restart") { str($0, "intent") == "recording" && str($0, "downtime").contains("appClosed") }
        XCTAssertEqual(str(a, "userStopped"), "0")
        sim("connect")
        _ = until("listening again") { str($0, "link") == "ready" && str($0, "state") == "listening" }
    }

    func testBoardRestartIsRestarted() {
        launch()
        pairedAndListening()
        let starts = int(ack(), "startsSent")
        sim("reboot")
        let a = until("START after board reboot") { self.int($0, "startsSent") > starts && self.str($0, "state") == "listening" }
        XCTAssertEqual(str(a, "intent"), "recording")
    }

    func testStopButtonIsTheOnlyLastingPauseAndSurvivesRelaunch() {
        launch()
        pairedAndListening()
        sim("stop")
        var a = until("stop noted") { self.str($0, "intent") == "stopped" }
        XCTAssertEqual(str(a, "userStopped"), "1")
        XCTAssertGreaterThan(int(a, "stopsSent"), 0)
        let starts = int(a, "startsSent")
        sim("reconnect")
        Thread.sleep(forTimeInterval: 3)
        XCTAssertEqual(int(ack(), "startsSent"), starts, "stopped: no automatic START")
        app.terminate()
        launch(fresh: false, file: "b")
        a = until("stop remembered") { self.str($0, "intent") == "stopped" }
        XCTAssertEqual(str(a, "userStopped"), "1")
        sim("connect")
        Thread.sleep(forTimeInterval: 2)
        XCTAssertEqual(str(ack(), "intent"), "stopped")
        sim("resume")
        a = until("wanted resume") { self.str($0, "intent") == "recording" && self.str($0, "state") == "listening" }
        XCTAssertEqual(str(a, "userStopped"), "0")
    }
}
