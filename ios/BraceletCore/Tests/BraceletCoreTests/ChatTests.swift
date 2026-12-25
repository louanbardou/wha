import XCTest
@testable import BraceletCore

final class ChatTests: XCTestCase {
    func testDictationKeepsWhatWasTypedAndEverySentence() {
        var text = DictationText(already: "Hello. ")
        text.hear("can you please")
        text.hear("can you please make me a PDF")
        XCTAssertEqual(text.text, "Hello. can you please make me a PDF")
        text.hear("and attach")                       // Apple starts over after a silence
        text.hear("and attach the transcript")
        XCTAssertEqual(text.text, "Hello. can you please make me a PDF and attach the transcript")
        text.hear("")                               // an empty result erases nothing
        XCTAssertTrue(text.text.hasSuffix("the transcript"))
    }

    func testACorrectionIsNotANewSentence() {
        var text = DictationText()
        text.hear("the meeting on Thursday night with")
        text.hear("the meeting on Thursday")
        XCTAssertEqual(text.text, "the meeting on Thursday")
    }

    func testAnAnnouncedEndKeepsEvenAShortSentence() {
        var text = DictationText()
        text.hear("yes", closesUtterance: true)
        text.hear("thanks")
        XCTAssertEqual(text.text, "yes thanks")
    }

    func testBodyCarriesTheThreadAndStaysSmall() throws {
        let long = String(repeating: "é", count: 5_000)
        let turns = (0..<8).map { AskThread.Turn(question: "q\($0) " + long, answer: long) }
        let id = UUID()
        let data = try AskThread.body(question: "and Friday?", web: false, id: id, history: turns)
        XCTAssertLessThanOrEqual(data.count, AskThread.maximumBody)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["id"] as? String, id.uuidString)
        XCTAssertNil(object["web"])
        let history = try XCTUnwrap(object["history"] as? [[String: String]])
        XCTAssertTrue(history.last?["q"]?.hasPrefix("q7") ?? false)
    }
}
