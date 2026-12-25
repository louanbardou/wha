import XCTest
@testable import BraceletCore

final class MuseSendTests: XCTestCase {
    private let suite = "MuseSendTests"
    private var defaults: UserDefaults!

    override func setUp() {
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    func testSameUnconfirmedTextKeepsItsIDEvenAfterRelaunch() {
        let first = MusePendingSend(defaults: defaults).clientID(for: "Hello")
        XCTAssertNotNil(UUID(uuidString: first))
        XCTAssertEqual(MusePendingSend(defaults: defaults).clientID(for: "Hello"), first)
    }

    func testEditedTextGetsANewID() {
        let pending = MusePendingSend(defaults: defaults)
        let first = pending.clientID(for: "Hello")
        let second = pending.clientID(for: "Hello!")
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(pending.clientID(for: "Hello!"), second)
        // Same on screen, different bytes: a different text for the server.
        XCTAssertNotEqual(pending.clientID(for: "caf\u{E9}"), pending.clientID(for: "cafe\u{301}"))
    }

    func testConfirmedSendIsForgotten() {
        let pending = MusePendingSend(defaults: defaults)
        let first = pending.clientID(for: "Hello")
        pending.confirm("another one")
        XCTAssertEqual(pending.clientID(for: "Hello"), first)
        pending.confirm(first)
        XCTAssertNotEqual(pending.clientID(for: "Hello"), first)
    }

    func testRequestIsVerbatimExceptOuterWhitespace() {
        XCTAssertEqual(MusePendingSend.request(from: " \n One  two\n\tthree **x** 👍  \n"), "One  two\n\tthree **x** 👍")
    }

    func testLengthLimits() {
        XCTAssertFalse(MusePendingSend.isSendable(""))
        XCTAssertTrue(MusePendingSend.isSendable(String(repeating: "a", count: 2000)))
        XCTAssertFalse(MusePendingSend.isSendable(String(repeating: "a", count: 2001)))
        // A single displayed character, several code points.
        XCTAssertFalse(MusePendingSend.isSendable(String(repeating: "👨‍👩‍👧", count: 500)))
    }
}
