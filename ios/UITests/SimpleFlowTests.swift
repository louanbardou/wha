import XCTest

/// The simple version, from sign-up to home then menus, with sample data.
final class SimpleFlowTests: XCTestCase {
    private var app = XCUIApplication()

    private func any(_ id: String) -> XCUIElement { app.descendants(matching: .any).matching(identifier: id).firstMatch }

    private func wait(_ element: XCUIElement, _ name: String, _ seconds: TimeInterval = 20, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element.waitForExistence(timeout: seconds), "missing: \(name)", file: file, line: line)
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot()); attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }

    private func type(_ id: String, _ text: String) {
        let field = any(id); wait(field, id); field.tap(); field.typeText(text)
    }

    func testOnboardingThenMenus() {
        continueAfterFailure = false
        app.launchArguments = ["-wha", "signup", "-whaSimple", "yes", "-voiceSpeed", "20", "-agentAlive", "yes"]
        app.launch()
        type("email", "name@example.com"); type("password", "longpassword1"); type("invite", "CODE")
        shot("01-signup")
        app.buttons["Continue"].tap()
        wait(app.buttons["agree"], "consent"); app.buttons["agree"].tap()
        wait(app.buttons["Pair"], "Pair"); shot("02-pair"); app.buttons["Pair"].tap()
        wait(app.buttons["Continue"], "end of voice", 60); shot("03-voice-done"); app.buttons["Continue"].tap()
        wait(app.buttons["agent-muse"], "agent choice"); shot("04-agent"); app.buttons["agent-muse"].tap()
        wait(app.buttons["agentDone"], "sign of life from the agent", 40); shot("05-connected"); app.buttons["agentDone"].tap()
        wait(app.buttons["wearStart"], "wear-the-band page"); shot("06-wear"); app.buttons["wearStart"].tap()
        wait(app.buttons["backgroundContinue"], "background page"); shot("06a-background"); app.buttons["backgroundContinue"].tap()
        wait(app.buttons["wordsStart"], "keywords"); shot("06b-words"); app.buttons["wordsStart"].tap()
        wait(any("battery"), "home"); shot("07-home")
        XCTAssertFalse(app.buttons["Pause for 30 minutes"].exists, "old screen")
    }

    private func menu(_ item: String) {
        let more = any("simpleMenu"); wait(more, "menu"); more.tap()
        let entry = app.buttons.matching(NSPredicate(format: "label == %@ AND identifier != 'simpleMenu'", item)).firstMatch
        wait(entry, item); entry.tap()
    }

    func testMenusAndBack() {
        continueAfterFailure = false
        app.launchArguments = ["-wha", "today", "-whaSimple", "yes"]
        app.launch()
        menu("Account")
        type("helpField", "Does it record while charging?")
        app.buttons["helpSend"].tap()
        wait(app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Charge the band'")).firstMatch, "help answer")
        shot("08-account")
        app.buttons.containing(NSPredicate(format: "label CONTAINS 'Back'")).firstMatch.tap()
        menu("My agent")
        wait(app.buttons["agent-claude"], "agents")
        app.buttons.containing(NSPredicate(format: "label CONTAINS 'Back'")).firstMatch.tap()
        wait(any("battery"), "back home"); shot("09-home")
    }
}
