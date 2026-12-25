import XCTest
@testable import BraceletCore

final class DayContextTests: XCTestCase {
    func testMarkdownKeepsTextAndBoldButNoLink() {
        let text = "**Bold** [here](https://evil.example) <https://evil.example/a> https://evil.example/b "
            + "www.evil.example a@evil.example [ref][1] ![img](https://evil.example/i.png) [x](tel:123)\n\n[1]: https://evil.example"
        let result = inlineMarkdown(text)
        for run in result.runs {
            XCTAssertNil(run.link)
            XCTAssertNil(run.imageURL)
        }
        XCTAssertTrue(String(result.characters).contains("here"))
        XCTAssertTrue(result.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
    }

    /// The test above only makes sense if the syntax does produce a link without cleaning.
    func testUnfilteredMarkdownWouldHaveALink() throws {
        let raw = try AttributedString(markdown: "[here](https://evil.example)")
        XCTAssertTrue(raw.runs.contains { $0.link != nil })
    }

    private struct Block: Decodable {
        let points: Lenient<[BlockPoint]>?
        let elements: Lenient<[BlockElement]>?
        let context: Lenient<LossyArray<ContextLink>>?
        let people: Lenient<LossyArray<String>>?
    }

    private func decode(_ json: String) throws -> Block {
        try JSONDecoder().decode(Block.self, from: Data(json.utf8))
    }

    func testMissingFields() throws {
        let block = try decode("{}")
        XCTAssertNil(block.elements)
        XCTAssertNil(block.context)
        XCTAssertNil(block.people)
    }

    func testElementsAndLinks() throws {
        let block = try decode("""
        {"elements":[{"text":"Topic","time_ms":1000,"links":[
            {"kind":"appel","source":"calls","time_ms":2000,"label":"L","detail":"D"},
            {"kind":"nouveau","source":"unknown","time_ms":2000,"label":"M"},
            {"source":"calls"}, 3]}],
         "context":[{"kind":"concordant","source":"git","time_ms":1,"label":"C","detail":""}, null],
         "people":["Alex", 4]}
        """)
        let element = try XCTUnwrap(block.elements?.value?.first)
        XCTAssertEqual(element.time, Date(timeIntervalSince1970: 1))
        XCTAssertEqual(element.links.map(\.kind), [.call, .sameMoment])
        XCTAssertEqual(element.links.map(\.sourceName), ["Phone", "Other source"])
        XCTAssertEqual(element.links.map(\.category), [.calls, .other])
        XCTAssertEqual(block.context?.value?.elements.map(\.category), [.work])
        XCTAssertEqual(block.people?.value?.elements, ["Alex"])
    }

    func testPoints() throws {
        let block = try decode("""
        {"points":[{"text":"Meeting; quote","time_ms":1000,"element_indexes":[2,0],"links":[
            {"kind":"appel","source":"calls","time_ms":2000,"label":"L"}, 3,
            {"kind":"meme_moment","source":"safari","time_ms":2000,"label":"M"},
            {"kind":"nouveau","source":"mail","time_ms":2000,"label":"N"}]},
          {"text":"Other","time_ms":3000,"element_indexes":[1]}]}
        """)
        let points = BlockPoint.usable(block.points?.value, subjectCount: 3)
        XCTAssertEqual(points.map(\.text), ["Meeting; quote", "Other"])
        XCTAssertEqual(points[0].time, Date(timeIntervalSince1970: 1))
        XCTAssertEqual(points[0].links.map(\.kind), [.call])
        XCTAssertTrue(points[1].links.isEmpty)
    }

    /// Missing, unreadable or incomplete: fall back to the detailed display.
    func testUnusablePoints() throws {
        for json in ["{}", #"{"points":[]}"#, #"{"points":"?"}"#, #"{"points":[{"time_ms":1}]}"#,
                     #"{"points":[{"text":"a","element_indexes":[0]}]}"#,
                     #"{"points":[{"text":"a","element_indexes":[0,0]}]}"#,
                     #"{"points":[{"text":"a","element_indexes":[0,2]}]}"#] {
            XCTAssertEqual(BlockPoint.usable(try decode(json).points?.value, subjectCount: 2), [], json)
        }
    }

    /// One unreadable topic: fall back to the list of topics rather than lose one.
    func testBrokenElementsFallBack() throws {
        XCTAssertNil(try decode(#"{"elements":[{"text":"a"},{"time_ms":1}]}"#).elements?.value)
        XCTAssertNil(try decode(#"{"elements":"?","context":{},"people":1}"#).elements?.value)
    }
}
