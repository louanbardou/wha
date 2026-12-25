import XCTest
@testable import BraceletCore

final class BatteryLogTests: XCTestCase {
    private func at(_ hours: Double) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + hours * 3600) }

    func testCycleEndsWhenPluggedIn() {
        var log = BatteryLog()
        log.record(percent: 100, at: at(0))
        log.record(percent: 50, at: at(10))
        XCTAssertEqual(log.current?.used, 50)
        XCTAssertTrue(log.past.isEmpty)
        log.close()
        XCTAssertNil(log.current)
        XCTAssertEqual(log.past.count, 1)
        XCTAssertEqual(log.fullChargeDuration!, 20 * 3600, accuracy: 1)
    }

    func testUnseenRechargeStartsANewCycleButNoiseDoesNot() {
        var log = BatteryLog()
        log.record(percent: 60, at: at(0))
        log.record(percent: 30, at: at(6))
        log.record(percent: 38, at: at(7)) // voltage noise
        XCTAssertEqual(log.cycles.count, 1)
        log.record(percent: 95, at: at(12))
        XCTAssertEqual(log.cycles.count, 2)
        XCTAssertEqual(log.past.first?.end, at(7))
        XCTAssertEqual(log.current?.startPercent, 95)
    }

    func testAverageWeighsLongCyclesAndIgnoresShortOnes() {
        var log = BatteryLog()
        log.record(percent: 100, at: at(0)); log.record(percent: 60, at: at(8)); log.record(percent: 20, at: at(16)); log.close()   // 20 h for 100%
        log.record(percent: 100, at: at(20)); log.record(percent: 90, at: at(21.5)); log.close() // drop too small
        log.record(percent: 80, at: at(30)); log.record(percent: 40, at: at(34))                 // 10 h for 100%
        XCTAssertEqual(log.measuredCount, 2)
        XCTAssertEqual(log.fullChargeDuration!, 20 * 3600 * 100 / 120, accuracy: 1)
        XCTAssertEqual(log.remaining!, log.fullChargeDuration! * 0.4, accuracy: 1)
    }

    func testNothingIsInventedAndBriefUnplugIsDropped() {
        var log = BatteryLog()
        XCTAssertNil(log.fullChargeDuration)
        XCTAssertNil(log.remaining)
        log.record(percent: 80, at: at(0)); log.record(percent: 79, at: at(0.05)); log.close()
        XCTAssertTrue(log.cycles.isEmpty)
    }

    func testLongSilenceStartsANewCycle() {
        var log = BatteryLog()
        log.record(percent: 80, at: at(0)); log.record(percent: 70, at: at(2))
        log.record(percent: 68, at: at(60))
        XCTAssertEqual(log.cycles.count, 2)
        XCTAssertEqual(log.past.first?.duration, 2 * 3600)
    }

    func testSurvivesSaving() throws {
        var log = BatteryLog()
        log.record(percent: 80, at: at(0))
        XCTAssertEqual(try JSONDecoder().decode(BatteryLog.self, from: JSONEncoder().encode(log)), log)
    }
}
