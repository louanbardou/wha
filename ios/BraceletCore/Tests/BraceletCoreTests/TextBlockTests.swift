import XCTest
@testable import BraceletCore

final class TextBlockTests: XCTestCase {
    func testParagraphsHeadingsAndLists() {
        let text = "**Short** answer.\nmore\n\n**Calls**\n- the first\n  which goes on\n* the second\n\n## Tasks\n1. one\n2) two\nconclusion"
        XCTAssertEqual(textBlocks(text), [
            .paragraph("**Short** answer.\nmore"), .heading("Calls"),
            .item(marker: "•", text: "the first which goes on"), .item(marker: "•", text: "the second"),
            .heading("Tasks"), .item(marker: "1.", text: "one"), .item(marker: "2)", text: "two"),
            .paragraph("conclusion")])
    }

    func testPlainSentencesAreNotMistaken() {
        XCTAssertEqual(textBlocks("**Thursday** at 2 pm, then **Friday**"), [.paragraph("**Thursday** at 2 pm, then **Friday**")])
        XCTAssertEqual(textBlocks("2026. A year\n-5 degrees"), [.paragraph("2026. A year\n-5 degrees")])
        XCTAssertEqual(textBlocks("  \n\n"), [])
    }

    func testLinesSurviveAndLinksDoNot() {
        let out = inlineMarkdownLines("[a](https://example.invalid)\nb")
        XCTAssertEqual(String(out.characters), "a\nb")
        XCTAssertTrue(out.runs.allSatisfy { $0.link == nil })
    }
}
