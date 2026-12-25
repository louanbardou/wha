import BraceletCore
import XCTest

final class AskWebTests: XCTestCase {
    private func object(_ data: Data) throws -> NSDictionary {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? NSDictionary)
    }

    func testBodyWithoutWebIsUnchanged() throws {
        XCTAssertEqual(try object(AskWeb.body(question: "When?", web: false)), ["question": "When?"])
    }

    func testBodyWithWebSendsABoolean() throws {
        let data = try AskWeb.body(question: "When?", web: true)
        XCTAssertEqual(try object(data), ["question": "When?", "web": true])
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("\"web\":true"))
    }

    func testWebSourceMark() {
        XCTAssertEqual(AskWeb.sourceText("[web] Title https://example.invalid"), "Title https://example.invalid")
        XCTAssertNil(AskWeb.sourceText("[calendar] Alex: demo"))
        XCTAssertNil(AskWeb.sourceText("we said [web] in the middle"))
        XCTAssertNil(AskWeb.sourceText("[web]no space"))
    }

    func testTimeoutCoversASlowWebSearch() {
        XCTAssertGreaterThanOrEqual(AskWeb.timeout, 210)
    }
}
