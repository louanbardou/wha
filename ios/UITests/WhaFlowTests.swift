import XCTest

/// The screen flows, on the Simulator, with sample data: no network,
/// no band, nothing is really deleted or sent, no notification makes a sound.
final class WhaFlowTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
    }

    private func launch(_ screen: String, state: String = "listening", extra: [String] = []) {
        app.launchArguments = ["-wha", screen, "-whaState", state] + extra
        app.launch()
    }

    // MARK: - Helpers

    @discardableResult
    private func wait(_ element: XCUIElement, _ timeout: TimeInterval = 8,
                      file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        XCTAssertTrue(element.waitForExistence(timeout: timeout), "missing: \(element)", file: file, line: line)
        return element
    }

    private func text(_ value: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label == %@", value)).firstMatch
    }

    private func containing(_ value: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", value)).firstMatch
    }

    private func button(_ name: String) -> XCUIElement { app.buttons[name].firstMatch }

    private func tap(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        let element = wait(button(name), file: file, line: line)
        element.tap()
    }

    private func gone(_ element: XCUIElement, _ timeout: TimeInterval = 8,
                      file: StaticString = #filePath, line: UInt = #line) {
        let done = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [done], timeout: timeout), .completed, "still there: \(element)", file: file, line: line)
    }

    private func type(_ value: String, into field: XCUIElement) {
        wait(field).tap()
        field.typeText(value)
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func rows() -> XCUIElementQuery { app.descendants(matching: .any).matching(identifier: "recording") }

    // MARK: - Welcome

    func testOnboardingFromStartToEnd() {
        launch("welcome")
        wait(app.descendants(matching: .any)["welcomeArt"].firstMatch)
        tap("Create account")
        wait(text("1 of 3"))
        XCTAssertFalse(button("Continue").isEnabled)
        type("name@example.com", into: app.textFields["email"])
        type("a long password", into: app.secureTextFields["password"])
        type("code", into: app.textFields["invite"])
        app.typeText("\n")
        tap("Continue")
        wait(text("Before you continue"))
        shot("consent")
        tap("agree")
        wait(text("2 of 3"))
        wait(text("Band found"))
        type("Night", into: app.textFields["bandName"])
        app.typeText("\n")
        tap("Pair")
        wait(containing("Tap twice"))
        tap("Next")
        wait(containing("Tap three times"))
        tap("Next")
        wait(text("Your voice"))
        wait(containing("wha. can mark which sentences"))
        shot("voice-agreement")
        tap("No thanks")
        wait(text("3 of 3"))
        tap("Create key")
        tap("Copy")
        wait(button("Copied"))
        tap("I pasted it")
        wait(containing("install wha. on your computer"))
        wait(button("Do it later"))
        tap("Email me the link")
        wait(text("Check your email"))
        tap("Continue")
        wait(app.textFields["askField"])
    }

    func testLinkNotSentCanBeLeftForLater() {
        launch("computer", extra: ["-linkResult", "network"])
        tap("Email me the link")
        wait(containing("Not sent: no connection"))
        shot("computer-failed")
        XCTAssertFalse(text("Check your email").exists)
        tap("Do it later")
        wait(app.textFields["askField"])
    }

    func testSubscriptionShowsTheLifetimeAdvantageAndCancels() {
        launch("band")
        app.buttons["menuSubscription"].tap()
        XCTAssertTrue(app.staticTexts["lifetimeBadge"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["€12.99"].exists)
        keep("subscription-trial")
        app.buttons["Cancel subscription"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Keep my subscription"].waitForExistence(timeout: 5))
        keep("subscription-confirm")
        app.buttons.matching(identifier: "Cancel subscription").allElementsBoundByIndex.last!.tap()
        XCTAssertTrue(app.buttons["resumeSubscription"].waitForExistence(timeout: 5))
        keep("subscription-canceled")
        app.buttons["resumeSubscription"].tap()
        XCTAssertTrue(app.buttons["Cancel subscription"].waitForExistence(timeout: 5))
    }

    func testSubscriptionNone() {
        launch("subscription", extra: ["-subscription", "none"])
        XCTAssertTrue(app.staticTexts["noSubscription"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Cancel subscription"].exists)
    }

    private func keep(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testSignInAndBack() {
        launch("welcome")
        tap("I already have an account")
        wait(text("Welcome back"))
        tap("Forgot password?")
        wait(app.alerts["Your password protects your data"])
        app.alerts.buttons["Close"].tap()
        tap("Forgot password?")
        app.alerts.buttons["Write to us"].tap()
        wait(button("contactSend"))
        tap("Cancel")
        tap("‹ Back")
        tap("I already have an account")
        type("name@example.com", into: app.textFields["email"])
        type("a long password", into: app.secureTextFields["password"])
        app.typeText("\n")
        tap("Sign in")
        tap("Not now")
        tap("Sign in")
        tap("agree")
        wait(app.textFields["askField"])
    }

    // MARK: - Voice: 30 to 60 s reading into the band's microphone

    /// Time goes 10 times faster: Done activates after 3 s, the automatic stop comes at 6 s.
    private let fast = ["-voiceSpeed", "10"]

    private func openPrepare(_ screen: String = "voiceintro", extra: [String] = []) {
        launch(screen, extra: fast + extra)
        if screen == "help" { tap("menuVoice") }
        wait(app.buttons["voiceStart"])
    }

    /// "Start": consent, text and recording in a single gesture; stopping and sending are automatic.
    private func read() {
        wait(app.descendants(matching: .any)["voiceText"])
    }

    func testVoiceOneScreenOneButton() {
        launch("voiceintro")
        wait(app.buttons["voiceStart"])
        XCTAssertFalse(app.switches.firstMatch.exists, "no pre-ticked box")
        XCTAssertFalse(app.descendants(matching: .any)["voiceText"].exists, "nothing is recorded before Start")
        shot("voice-start")
    }

    func testVoiceReadingFromStartToSavedPrint() {
        openPrepare()
        wait(text("Read a short text aloud, about one minute, with your band on your wrist."))
        wait(text("Band ready"))
        wait(containing("This is wha, a band that remembers your day"))
        wait(text("Your band is hearing you"))
        shot("voice-reading")
        wait(text("Sentences are now labelled as yours or not. Some will stay uncertain."), 12)
        wait(text("Sentences are now labelled as yours or not. Some will stay uncertain."))
        shot("voice-saved")
        tap("Done")
        wait(containing("Connect wha. to your agent"))
    }


    func testVoiceReadingStopsByItselfAtSixtySeconds() {
        openPrepare()
        read()
        wait(text("Sentences are now labelled as yours or not. Some will stay uncertain."), 12)
    }

    func testVoiceBandConditionsBeforeReading() {
        let cases: [(String, String)] = [
            ("disconnected", "Band not connected"), ("charging", "Take the band off the charger"),
            ("paused", "Band is paused"), ("backlog", "Band is still sending earlier audio: about 4 min left"),
        ]
        for (state, line) in cases {
            app.terminate()
            openPrepare(extra: ["-voiceBand", state])
            wait(text(line))
            XCTAssertFalse(app.buttons["voiceStart"].isEnabled, state)
            XCTAssertEqual(button("Resume").exists, state == "paused", state)
        }
        app.terminate()
        openPrepare(extra: ["-voiceBand", "noisy"])
        wait(text("It is noisy here"))
        XCTAssertTrue(app.buttons["voiceStart"].isEnabled)
        shot("voice-noisy")
        tap("Later")
        wait(containing("Connect wha. to your agent"))
    }

    func testVoiceBandNotPickingUpTheVoice() {
        openPrepare(extra: ["-voiceHearing", "no"])
        read()
        wait(text("Your band is not picking up your voice"))
    }

    func testVoiceFailuresShowTheDecidedTexts() {
        let cases: [(String, String)] = [
            ("too_short", "Not enough speech. Read the whole text, at your normal pace."),
            ("too_noisy", "Too much noise to make a voice print. Try somewhere quieter."),
            ("several_voices", "Another voice was heard. Read again when you are alone."),
            ("music", "Music was playing. Pause it and read again."),
            ("gaps", "Part of the recording is missing."),
            ("failed", "The reading could not be sent. Please read again."),
        ]
        for (reason, message) in cases {
            app.terminate()
            openPrepare(extra: ["-voiceResult", reason])
            read()
            wait(text(message), 12)
            wait(button("Read again"))
            if reason == "music" { shot("voice-failed-music") }
            tap("Read again")
            wait(text("Read a short text"))
        }
    }

    func testVoiceBandDisconnectingDuringTheReading() {
        openPrepare(extra: ["-voiceDrop", "yes"])
        wait(text("Your band disconnected. The reading was not completed."), 12)
        shot("voice-disconnected")
        tap("Try again")
        wait(text("Read a short text"))
    }

    func testVoiceNotSentYetKeepsTheRecording() {
        openPrepare(extra: ["-voiceResult", "network"])
        read()
        wait(text("Sending to your server…"), 12)
        wait(text("Not sent yet. The recording is kept and will be sent when possible."), 12)
        wait(text("You can leave this screen. wha. will finish when it can."))
        shot("voice-late")
        tap("Continue")
        wait(containing("Connect wha. to your agent"))
    }

    func testVoiceSlowCheckLeavesTheScreenFree() {
        openPrepare(extra: ["-voiceResult", "slow"])
        read()
        wait(text("Received. Checking the recording…"), 12)
        tap("Continue")
        wait(containing("Connect wha. to your agent"))
    }

    // MARK: - Voice: Help › Your voice

    func testVoiceLineStartsOffAndTurnsOn() {
        launch("help", extra: fast)
        XCTAssertTrue(wait(button("menuVoice")).label.contains("Off"))
        tap("menuVoice")
        wait(text("Off"))
        tap("Turn on")
        wait(text("wha. can mark which sentences in your recordings are yours. For that, your server computes a voice print from a short reading: numbers that describe how your voice sounds."))
        tap("I agree")
        wait(text("Read a short text"))
        read()
        wait(text("Sentences are now labelled as yours or not. Some will stay uncertain."), 12)
        tap("Continue")
        wait(text("On"))
        wait(containing("Set on"))
        shot("voice-on")
        tap("‹ Help")
        XCTAssertTrue(wait(button("menuVoice")).label.contains("On"))
    }


    func testVoicePageWithAnActivePrintReadsAgainOrDeletes() {
        launch("voice", extra: ["-voiceState", "on"] + fast)
        wait(text("On"))
        wait(text("Set on 6 Dec, from your reading"))
        tap("Read again")
        wait(text("Read a short text"))
        tap("‹ Your voice")
        tap("Delete my voice print")
        wait(text("Delete your voice print?"))
        wait(text("The print, its voice vectors and all labels are deleted from your server. Your recordings and journal stay."))
        shot("voice-delete")
        tap("Keep it")
        gone(text("Delete your voice print?"))
        wait(text("On"))
        tap("Delete my voice print")
        app.buttons.matching(identifier: "confirmDestroy").firstMatch.tap()
        wait(text("Off"))
        wait(button("Turn on"))
        tap("‹ Help")
        XCTAssertTrue(wait(button("menuVoice")).label.contains("Off"))
    }

    func testVoiceDeletionNotConfirmedStaysOwed() {
        launch("voice", extra: ["-voiceState", "on", "-voiceDelete", "network"])
        tap("Delete my voice print")
        app.buttons.matching(identifier: "confirmDestroy").firstMatch.tap()
        wait(text("Deleting"))
        wait(text("Will be deleted once the server can be reached."))
        XCTAssertFalse(button("Read again").exists)
        tap("‹ Help")
        XCTAssertTrue(wait(button("menuVoice")).label.contains("Deleting"))
    }

    func testVoicePageWhileSendingAndWaiting() {
        launch("voice", extra: ["-voiceState", "checking", "-voiceResult", "slow"])
        wait(text("Checking"))
        wait(text("Received. Checking the recording…"))
        tap("Cancel reading")
        wait(text("Not set"))
        app.terminate()
        launch("voice", extra: ["-voiceState", "pending", "-voiceResult", "network"])
        wait(text("Waiting to send"))
        wait(text("Waiting for your server"))
        shot("voice-waiting")
    }

    func testVoiceFailureShownOnThePageAndRefusalAsksAgain() {
        launch("voice", extra: ["-voiceState", "failed", "-voiceFailure", "several_voices"])
        wait(text("Another voice was heard. Read again when you are alone."))
        tap("Read again")
        wait(text("Read a short text"))
        app.terminate()
        launch("voice", extra: ["-voiceState", "failed", "-voiceFailure", "off"])
        wait(text("Voice labels are off."))
        tap("Turn on")
        wait(button("I agree"))
    }

    func testAccountDeletionWaitsForTheVoicePrintToBeErased() {
        launch("account", extra: ["-voiceState", "on", "-voiceDelete", "network"])
        tap("Delete my account")
        app.buttons.matching(identifier: "confirmDestroy").firstMatch.tap()
        wait(containing("No connection"))
        XCTAssertFalse(button("Create account").exists)
    }

    // MARK: - Agent key

    func testAgentKeyIsCreatedThenReplacedOnConfirmation() {
        launch("agent")
        wait(button("Create key"))
        XCTAssertFalse(button("Copy").exists)
        XCTAssertFalse(containing("[YOUR KEY]").exists)
        shot("agent")
        tap("Create key")
        wait(button("Copy"))
        XCTAssertFalse(containing("wha_sample_key_0123456789").exists)
        tap("Copy")
        wait(button("Copied"))
        shot("agent-key")
        tap("Replace key")
        wait(text("Replace your key?"))
        tap("Keep my key")
        gone(text("Replace your key?"))
        wait(button("Copied"))
    }

    func testExistingAgentKeyAsksBeforeReplacing() {
        launch("agent", extra: ["-agentKey", "set"])
        tap("Replace key")
        wait(text("Replace your key?"))
        shot("agent-replace")
        app.buttons.matching(identifier: "confirmDestroy").firstMatch.tap()
        wait(button("Copy"))
    }

    func testAgentKeyFailureIsSaid() {
        launch("agent", extra: ["-agentResult", "network"])
        tap("Create key")
        wait(containing("No connection"))
        XCTAssertFalse(button("Copy").exists)
        tap("I pasted it")
    }

    // MARK: - Today

    func testSkipAndSendTasks() {
        launch("today")
        wait(text("Send Sam the photos"))
        shot("main")
        tap("Skip Send Sam the photos")
        gone(text("Send Sam the photos"))
        tap("Send to your agent: Prepare the quote by Friday")
        wait(containing("Sent to your agent"))
        shot("main-sent")
        gone(text("Prepare the quote by Friday"))
        tap("Skip Dinner on Sunday, 8 pm")
        wait(text("Nothing to do yet."))
    }

    /// During the day the server has no overview yet: the list comes from the conversations.
    func testTasksComeFromConversationsDuringTheDay() {
        launch("today", state: "daytime")
        wait(text("Bring dessert on Sunday"))
        wait(text("Prepare the quote by Friday"))
        wait(text("Send Sam the photos"))
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "send").count, 3)  // three at most
    }

    func testTaskStaysWhenNotSent() {
        launch("today", extra: ["-museResult", "network"])
        tap("Send to your agent: Prepare the quote by Friday")
        wait(containing("Not sent"))
        XCTAssertTrue(text("Prepare the quote by Friday").exists)
    }

    func testNoAgentOnTheAccount() {
        launch("today", extra: ["-museResult", "noagent"])
        tap("Send to your agent: Prepare the quote by Friday")
        wait(containing("No agent is connected to your account."))
        XCTAssertTrue(text("Prepare the quote by Friday").exists)
    }

    func testAskThenHandToAgent() {
        launch("today")
        tap("What did I promise today?")
        wait(containing("Lunch on Thursday, and the photos."))
        gone(text("Heard today at 13:00"))  // quotes are folded
        tap("sources")
        wait(text("Heard today at 13:00"))
        tap("action")
        wait(text("For your agent"))
        shot("answer-confirm")
        tap("Send to agent")
        wait(text("Sent to your agent."))
        type("And tomorrow?", into: app.textFields["askField"])
        tap("Ask")
        wait(text("And tomorrow?"))
        shot("answer-followup")
        tap("closeAnswer")
        wait(text("Prepare the quote by Friday"))
        gone(text("Send Sam the photos"))
        gone(text("What did I promise today?"))  // a question asked does not come back
    }

    func testStopThenEdit() {
        launch("today")
        type("Slow question", into: app.textFields["askField"])
        tap("Ask")
        tap("Stop the answer")
        wait(text("Stopped."))
        shot("stopped")
        tap("Edit")
        XCTAssertEqual(app.textFields["askField"].value as? String, "Slow question")
    }

    func testMessageForTheAgentIsConfirmedTwice() {
        launch("today")
        type("Send the notes to Muse", into: app.textFields["askField"])
        tap("Ask")
        wait(containing("preparing your message"))
        wait(containing("Sent to Muse"))
        shot("delivered")
    }

    func testAskByTyping() {
        launch("today")
        type("Who called?", into: app.textFields["askField"])
        tap("Ask")
        wait(text("Who called?"))
        wait(containing("Lunch on Thursday"))
        // Everything stays on the same page: title, ring, input bar; the list makes room.
        XCTAssertTrue(button("openBand").exists)
        XCTAssertFalse(button("‹ Back").exists)
        XCTAssertFalse(text("Prepare the quote by Friday").exists)
        XCTAssertEqual(app.textFields["askField"].placeholderValue, "Ask a follow-up")
        shot("answer")
        tap("closeAnswer")
        wait(text("Prepare the quote by Friday"))
        wait(button("What did I promise today?"))
    }

    // MARK: - Server tasks and questions

    func testServerTasksAsCards() {
        launch("today", extra: ["-today", "generated"])
        wait(text("Send Sam the photos from June"))
        XCTAssertFalse(containing("PREPARE").exists)
        XCTAssertFalse(containing("ACTION").exists)
        XCTAssertFalse(containing("yesterday").exists)
        wait(button("What is left to do before pitch day?"))
        XCTAssertFalse(button("What did I promise today?").exists)
        XCTAssertFalse(text("Prepare the quote by Friday").exists)
        shot("tasks-cards")
        tap("Skip Email the quote to the partner")
        gone(text("Email the quote to the partner"))
        tap("Send to your agent: Prepare the pitch deck for pitch day")
        wait(containing("Sent to your agent"))
        gone(text("Prepare the pitch deck for pitch day"))
    }

    func testCardShowsTheQuoteAndSendsTheCorrectedText() {
        launch("today", extra: ["-today", "generated"])
        wait(text("Send Sam the photos from June")).tap()
        wait(containing("Heard: “Can you send me the photos from June?”"))
        let field = wait(app.descendants(matching: .any).matching(identifier: "taskEdit").firstMatch)
        shot("tasks-open")
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.5)).tap()
        wait(app.keyboards.firstMatch)
        app.typeText(" today")
        shot("tasks-editing")
        tap("taskDone")
        wait(text("Send Sam the photos from June today"))
        gone(app.staticTexts["taskQuote"])
        tap("Send to your agent: Send Sam the photos from June today")
        wait(containing("Sent to your agent"))
        gone(text("Send Sam the photos from June today"))
    }

    func testCorrectedTaskStaysWhenNotSent() {
        launch("today", extra: ["-today", "generated", "-museResult", "network"])
        tap("Send to your agent: Email the quote to the partner")
        wait(containing("Not sent"))
        XCTAssertTrue(text("Email the quote to the partner").exists)
    }

    func testNewListArrivesWhileUpdating() {
        launch("today", extra: ["-today", "updating"])
        wait(text("Send Sam the photos from June"))
        XCTAssertFalse(text("Book the room for Monday").exists)
        wait(text("Book the room for Monday"), 25)
    }

    func testNeverGeneratedOrUnreachableKeepsTheOldList() {
        for mode in ["never", "down"] {
            launch("today", extra: ["-today", mode])
            wait(text("Prepare the quote by Friday"))
            wait(button("What did I promise today?"))
            XCTAssertFalse(containing("TO DO").exists)
            shot("tasks-fallback-\(mode)")
            app.terminate()
        }
    }

    func testGeneratedEmptyList() {
        launch("today", extra: ["-today", "empty"])
        wait(text("Nothing to do yet."))
        wait(button("What did I promise today?"))
    }

    func testAboutYouIsSavedAndCapped() {
        launch("help")
        tap("menuAbout")
        wait(containing("A few lines help"))
        shot("about-empty")
        let field = wait(app.descendants(matching: .any).matching(identifier: "aboutText").firstMatch)
        field.tap()
        app.typeText("I build a wearable. My agent can draft emails.")
        wait(text("46/600"))
        shot("about-filled")
        tap("aboutSave")
        wait(containing("Saved"))
        tap("menuAbout")
        wait(text("46/600"))
    }

    func testAboutYouFailures() {
        launch("about", extra: ["-profileResult", "load"])
        wait(containing("Couldn’t load your text"))
        XCTAssertFalse(button("aboutSave").isEnabled)
        wait(button("Try again"))
        app.terminate()
        launch("about", extra: ["-profileResult", "network"])
        wait(text("0/600"))
        tap("aboutSave")
        wait(containing("Not saved"))
        shot("about-failed")
    }

    // MARK: - States

    func testPairingLost() {
        launch("today", state: "unpaired")
        wait(containing("pairing lost"))
        shot("unpaired")
        tap("pairLost")
        wait(containing("Name your band"))
    }

    func testStatusDetails() {
        let cases = [("music", "Paused for the music?", "Playing on Kitchen speaker."),
                     ("resting", "Resting · band is still", "Pick it up to resume."),
                     ("charging", "Charging · 54%", "It listens again once unplugged."),
                     ("disconnected", "Band not connected", "Last seen at 14:12."),
                     ("offline", "Listening · phone offline", "Your list updates once you are online.")]
        for (state, title, detail) in cases {
            launch("today", state: state)
            wait(button(title)).tap()
            wait(text(detail))
            shot("state-\(state)")
            app.terminate()
        }
    }

    func testOfflineDisablesAsk() {
        launch("today", state: "offline")
        wait(app.textFields["askField"])
        XCTAssertFalse(app.textFields["askField"].isEnabled)
        XCTAssertEqual(app.textFields["askField"].placeholderValue, "Ask needs internet")
        XCTAssertFalse(button("What did I promise today?").exists)
    }

    func testLowBatteryAndEmpty() {
        launch("today", state: "low")
        wait(containing("Battery low · 12%"))
        wait(containing("Charge tonight."))
        XCTAssertFalse(containing(" left").exists)
        app.terminate()
        launch("today", state: "empty")
        wait(text("Nothing to do yet."))
    }

    // MARK: - Band

    func testPauseExtendResume() {
        launch("today")
        tap("openBand")
        XCTAssertEqual(wait(button("bandTitle")).label, "Your band")
        tap("Pause for 30 minutes")
        wait(text("30 min left"))
        tap("+ 30 min")
        wait(text("60 min left"))
        shot("band-paused")
        tap("Resume now")
        wait(button("Pause for 30 minutes"))
        tap("Done")
        wait(app.textFields["askField"])
    }

    func testBandMenuHasNoGaps() {
        launch("band")
        wait(button("menuRecordings"))
        XCTAssertFalse(button("menuGaps").exists)
        XCTAssertFalse(text("Gaps").exists)
        shot("band-menu")
    }

    func testStoppedBandOffersResume() {
        launch("band", state: "stopped")
        wait(text("Stopped"))
        tap("Resume recording")
    }

    func testResumeFromMain() {
        launch("today", state: "paused")
        wait(containing("Paused · "))
        tap("Resume now")
        gone(button("Resume now"))
        wait(text("Listening"))
    }

    func testStreak() {
        launch("band")
        tap("menuStreak")
        wait(text("day streak"))
        wait(text("6"))
        wait(text("Best: 12 days"))
        wait(containing("9 h 12 min"))
        tap("‹ Your band")
        wait(button("menuStreak"))
    }

    // MARK: - Recordings

    func testSwipeDeleteAndUndo() {
        launch("recordings")
        wait(containing("Call with Mum"))
        XCTAssertEqual(rows().count, 4)
        rows().element(boundBy: 0).swipeLeft()
        wait(button("swipeDelete"))
        shot("recordings-swipe")
        button("swipeDelete").tap()
        wait(containing("Call with Mum deleted"))
        shot("recordings-deleted")
        tap("Undo")
        wait(containing("Call with Mum"))
        XCTAssertEqual(rows().count, 4)
    }

    func testDeletionIsFinalAfterDelay() {
        launch("recordings")
        wait(containing("Call with Mum"))
        rows().element(boundBy: 0).swipeLeft()
        tap("swipeDelete")
        gone(button("Undo"), 12)
        XCTAssertEqual(rows().count, 3)
        tap("day1")
        wait(text("Nothing recorded this day."))
        tap("day0")
        wait(containing("Team meeting"))
        XCTAssertEqual(rows().count, 3)
    }

    /// The past on the left, the future on the right, today in the centre on opening.
    func testCalendarScrollsBothWays() {
        launch("recordings")
        wait(containing("Call with Mum"))
        let middle = app.windows.firstMatch.frame.midX
        XCTAssertEqual(wait(button("day0")).frame.midX, middle, accuracy: 4)
        XCTAssertLessThan(button("day1").frame.midX, middle)
        XCTAssertGreaterThan(button("dayAhead1").frame.midX, middle)
        XCTAssertFalse(button("backToToday").exists)
        shot("calendar-open")
        let y = button("day0").frame.midY / app.windows.firstMatch.frame.height
        func drag(from: CGFloat, to: CGFloat) {
            app.coordinate(withNormalizedOffset: CGVector(dx: from, dy: y)).press(
                forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: to, dy: y)),
                withVelocity: .fast, thenHoldForDuration: 0.3)
        }
        // `isHittable` fails on a cell off screen: look at the frames.
        func todayOnScreen() -> Bool {
            let today = button("day0")
            return today.exists && app.windows.firstMatch.frame.intersects(today.frame)
        }
        func visibleDay(_ prefix: String) -> XCUIElement {
            let days = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix))
            return days.allElementsBoundByIndex.first { abs($0.frame.midX - middle) < 60 } ?? days.firstMatch
        }
        for _ in 0..<3 { drag(from: 0.15, to: 0.9) }
        XCTAssertFalse(todayOnScreen())
        visibleDay("day").tap()
        wait(text("Nothing recorded this day."))
        shot("calendar-past")
        tap("backToToday")
        wait(containing("Team meeting"))
        XCTAssertEqual(button("day0").frame.midX, middle, accuracy: 4)
        for _ in 0..<3 { drag(from: 0.9, to: 0.15) }
        XCTAssertFalse(todayOnScreen())
        visibleDay("dayAhead").tap()
        wait(text("This day hasn’t happened yet."))
        XCTAssertFalse(button("Delete this day").exists)
        shot("calendar-future")
        tap("backToToday")
        wait(containing("Team meeting"))
    }

    /// The chosen day stays chosen when coming back from a conversation.
    func testSelectedDayKeptAfterDetail() {
        launch("recordings")
        wait(containing("Team meeting"))
        rows().element(boundBy: 1).tap()
        wait(text("The quote is due on Friday."))
        tap("back")
        wait(containing("Call with Mum"))
        XCTAssertEqual(wait(button("day0")).frame.midX, app.windows.firstMatch.frame.midX, accuracy: 4)
        XCTAssertTrue(button("day0").isSelected)
    }

    func testFailedDeletionComesBack() {
        launch("recordings", extra: ["-deleteResult", "network"])
        wait(containing("Call with Mum"))
        rows().element(boundBy: 0).swipeLeft()
        tap("swipeDelete")
        wait(containing("Not deleted"), 14)
        XCTAssertEqual(rows().count, 4)
    }

    func testDeleteThisDay() {
        launch("recordings")
        XCTAssertFalse(button("Delete all recordings").exists)
        tap("Delete this day")
        wait(text("Delete Saturday 5 December?"))
        wait(text("Every conversation, summary and task from that day leaves your journal."))
        shot("recordings-delete-day")
        tap("Keep this day")
        gone(text("Delete Saturday 5 December?"))
        XCTAssertEqual(rows().count, 4)
        tap("Delete this day")
        app.buttons.matching(identifier: "confirmDestroy").firstMatch.tap()
        wait(text("Nothing recorded this day."), 12)
        XCTAssertFalse(button("Delete this day").exists)
    }

    /// Failures are never shown, and the server blocks become cards.
    func testBlocksAreCardsAndFailuresAreHidden() {
        launch("recordings", extra: ["-recordings", "blocks"])
        wait(containing("Dessert for Sunday"))
        XCTAssertEqual(rows().count, 3)
        for junk in ["Unclear Input", "Brief utterance", "Insufficient Transcript", "Short Exclamation", "Unclear conversation"] {
            XCTAssertFalse(containing(junk).exists, junk)
        }
        wait(containing("08:30 to 10:31 · 2 conversations"))
        shot("recordings-blocks")
        rows().element(boundBy: 0).tap()
        wait(text("Dinner at Mum’s on Sunday at 8 pm, and the quote is due on Friday."))
        XCTAssertEqual(rows().count, 2)
        shot("recordings-block-screen")
        rows().element(boundBy: 1).tap()
        wait(text("The quote is due on Friday."))
    }

    func testSwipeDeletesWholeBlockWithUndo() {
        launch("recordings", extra: ["-recordings", "blocks"])
        wait(containing("Dessert for Sunday"))
        rows().element(boundBy: 0).swipeLeft()
        tap("swipeDelete")
        wait(containing("2 conversations deleted"))
        XCTAssertEqual(rows().count, 2)
        tap("Undo")
        wait(containing("Dessert for Sunday"))
        XCTAssertEqual(rows().count, 3)
        rows().element(boundBy: 0).swipeLeft()
        tap("swipeDelete")
        gone(button("Undo"), 12)
        XCTAssertEqual(rows().count, 2)
    }

    /// 40 conversations and 6 failures: eight cards at most, all visible without scrolling.
    func testFortyConversationsMakeAtMostEightCards() {
        launch("recordings", extra: ["-recordings", "many"])
        wait(containing("Coffee with Maya"))
        XCTAssertEqual(rows().count, 8)
        XCTAssertFalse(containing("Unclear Input").exists)
        for card in 0..<8 { XCTAssertTrue(rows().element(boundBy: card).isHittable, "card \(card)") }
        shot("recordings-many")
        tap("Delete this day")
        app.buttons.matching(identifier: "confirmDestroy").firstMatch.tap()
        wait(text("Nothing recorded this day."), 12)
    }

    func testMoment() {
        launch("recordings")
        wait(containing("Lunch with Sam")).tap()
        wait(text("13:00 · 42 min"))
        wait(text("Maya got into dance school!"))
        tap("Send to your agent: Add lunch on Thursday")
        wait(containing("Sent to your agent"))
        shot("moment")
        tap("deleteMoment")
        wait(containing("Lunch with Sam deleted"))
        tap("Undo")
        wait(containing("Lunch with Sam"))
    }

    // MARK: - Settings

    func testPrivacy() {
        launch("privacy")
        let toggle = wait(app.switches["searchWeb"])
        XCTAssertEqual(toggle.value as? String, "0")
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertEqual(toggle.value as? String, "1")
        // No "Delete everything": a day is deleted from Recordings, everything from the account.
        XCTAssertFalse(button("Delete everything").exists)
        wait(app.descendants(matching: .any)["privacyPolicy"].firstMatch)
    }

    func testSignOut() {
        launch("account")
        wait(text("name@example.com"))
        tap("signOut")
        wait(button("Create account"))
    }

    func testDeleteAccount() {
        launch("account")
        tap("Delete my account")
        wait(text("Delete my account?"))
        shot("delete-account")
        tap("Keep my account")
        gone(text("Delete my account?"))
        tap("Delete my account")
        app.buttons.matching(identifier: "confirmDestroy").firstMatch.tap()
        wait(button("Create account"))
    }

    func testHelp() {
        launch("help")
        wait(containing("Connect your agent")).tap()
        wait(containing("Connect wha. to your agent"))
        tap("I pasted it")
        wait(containing("My band is not listening")).tap()
        wait(text("Check these three things."))
        wait(containing("68%"))
        tap("Pair the band again")
        wait(containing("Erase the pairing"))
        tap("Pair the band")
        wait(text("Band found"))
        tap("Pair")
        tap("‹ Not listening?")
        tap("‹ Help")
    }

    private func writeContact(_ value: String) {
        tap("contact")
        wait(button("contactSend"))
        XCTAssertFalse(button("contactSend").isEnabled)
        wait(app.keyboards.firstMatch)
        app.typeText(value)
    }

    func testContactIsConfirmed() {
        launch("help")
        writeContact("Hello")
        shot("contact")
        tap("contactSend")
        wait(text("Message sent"))
        gone(button("contactSend"))
        shot("contact-sent")
    }

    func testContactFailureKeepsTheMessage() {
        launch("help", extra: ["-contactResult", "network"])
        writeContact("Hello")
        tap("contactSend")
        wait(containing("Not sent: no connection"))
        shot("contact-failed")
        XCTAssertTrue(button("contactSend").isEnabled)
        XCTAssertTrue(containing("Hello").exists || app.textViews["contactMessage"].value as? String == "Hello"
                      || app.textFields["contactMessage"].value as? String == "Hello")
        XCTAssertFalse(text("Message sent").exists)
    }

    private func version() -> XCUIElement { wait(app.staticTexts["version"]) }

    func testThreeTapsOpenSettingsForTheDeveloper() {
        launch("help", extra: ["-developer", "yes"])
        XCTAssertFalse(containing("Advanced").exists)
        shot("help")
        let line = version()
        XCTAssertTrue(line.label.hasPrefix("wha. "))
        line.tap(withNumberOfTaps: 2, numberOfTouches: 1)
        XCTAssertFalse(text("Advanced").waitForExistence(timeout: 2))
        line.tap(withNumberOfTaps: 3, numberOfTouches: 1)
        wait(text("Advanced"))
        shot("advanced")
        tap("‹ Help")
        wait(containing("Pair the band again"))
    }

    func testVersionDoesNothingForOthers() {
        launch("help")
        let line = version()
        line.tap(withNumberOfTaps: 3, numberOfTouches: 1)
        line.tap(withNumberOfTaps: 5, numberOfTouches: 1)
        XCTAssertFalse(text("Advanced").waitForExistence(timeout: 2))
        XCTAssertTrue(containing("Pair the band again").exists)
    }

    func testBandCarriesItsName() {
        launch("band", extra: ["-bandName", "Night"])
        XCTAssertEqual(wait(button("bandTitle")).label, "Night")
        XCTAssertFalse(containing(" left").exists)
        shot("band-named")
        tap("menuHelp")
        tap("‹ Night")
        tap("menuStreak")
        wait(text("day streak"))
        XCTAssertFalse(containing("h left").exists)
        shot("streak-named")
        tap("‹ Night")
        tap("bandTitle")
        let field = wait(app.alerts["Name your band"]).textFields.firstMatch
        field.tap()
        field.typeText(" 2")
        app.alerts.buttons["Save"].tap()
        wait(button("Night 2"))
    }

    // MARK: - Notifications

    func testNotificationBanners() {
        let cases = [("paused", "Recording paused"), ("battery", "Band battery low: 14%"), ("queued", "Task not sent: no internet"),
                     ("disconnected", "Band disconnected"), ("bluetooth", "Bluetooth is off"), ("sent", "Task sent to your agent"),
                     ("resumed", "Listening again")]
        let board = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for (name, title) in cases {
            launch("today", extra: ["-whaNotify", name])
            let allow = board.buttons["Allow"]
            if allow.waitForExistence(timeout: 2) { allow.tap() }
            let banner = board.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
            XCTAssertTrue(banner.waitForExistence(timeout: 12), "no banner: \(title)")
            shot("notification-\(name)")
            app.terminate()
        }
    }
}
