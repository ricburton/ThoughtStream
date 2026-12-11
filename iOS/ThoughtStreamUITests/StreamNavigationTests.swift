import XCTest

final class StreamNavigationTests: XCTestCase {
    private let app = XCUIApplication()

    override func setUpWithError() throws {
        continueAfterFailure = false
        app.launchArguments = ["-preview-fixture", "-overview-fixture", "-model-log-fixture"]
        app.launch()
    }

    // Duo's app frame can retain portrait dimensions while the inner display is landscape.
    private var workspace: XCUIElement { app.descendants(matching: .any)["chat-workspace"].firstMatch }
    private var workspaceFrame: CGRect { workspace.frame }

    private func title(_ name: String) -> XCUIElement { app.staticTexts["pane-title-" + name] }

    private func assertVisible(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let visible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            element.exists && element.isHittable && self.workspaceFrame.contains(
                CGPoint(x: element.frame.midX, y: element.frame.midY))
        }, object: nil)
        let result = XCTWaiter.wait(for: [visible], timeout: 5)
        if result != .completed {
            capture("Unexpected chat position")
            if element.exists {
                XCTFail("Unexpected frame \(element.frame) within \(workspaceFrame), hittable \(element.isHittable)", file: file, line: line)
            }
        }
        XCTAssertEqual(result, .completed, file: file, line: line)
    }

    private func swipe(from x: Double, to end: Double) {
        func point(_ fraction: Double) -> XCUICoordinate {
            workspace.coordinate(withNormalizedOffset: CGVector(dx: fraction, dy: 0.43))
        }
        point(x).press(forDuration: 0.04, thenDragTo: point(end))
    }

    private func capture(_ name: String) {
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }

    private func hideKeyboard() {
        let button = app.buttons["Hide keyboard"]
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons.matching(identifier: "Hide keyboard").count, 1)
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        button.tap()
        let hidden = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"),
                                               object: app.keyboards.firstMatch)
        XCTAssertEqual(XCTWaiter.wait(for: [hidden], timeout: 5), .completed)
    }

    func testReconnectDisconnectedChatKeepsItsTranscriptAndDraft() {
        app.launchArguments = ["-preview-fixture", "-reconnect-fixture"]
        app.launch()
        assertVisible(title("Disconnected chat"))
        app.buttons["Connect account"].tap()
        let reconnect = app.buttons["Reconnect chat"]
        XCTAssertTrue(reconnect.waitForExistence(timeout: 5))
        reconnect.tap()
        assertVisible(title("Disconnected chat"))
        assertVisible(app.staticTexts["An earlier reply"])
        XCTAssertEqual(app.textFields["Message"].value as? String, "My unsent draft")
        XCTAssertTrue(app.buttons["Send message"].isEnabled)
    }

    func testHideKeyboardPreservesChatDraft() {
        app.buttons["New chat"].tap()
        let message = app.textFields.firstMatch
        XCTAssertTrue(message.waitForExistence(timeout: 5))
        message.tap()
        message.typeText("Unsent draft")
        hideKeyboard()
        XCTAssertEqual(message.value as? String, "Unsent draft")
        message.tap()
        message.typeText(" continued")
        let edited = message.value as? String
        XCTAssertTrue(edited?.contains("continued") == true)
        hideKeyboard()
        XCTAssertEqual(message.value as? String, edited)
    }

    func testChatGPTSetupFromAgentAccounts() {
        app.buttons["Agent accounts"].tap()
        let setup = app.buttons["Connect to ChatGPT"]
        XCTAssertTrue(setup.waitForExistence(timeout: 5))
        setup.tap()
        XCTAssertTrue(app.navigationBars["ChatGPT tools"].waitForExistence(timeout: 5))

        for (label, url) in [
            ("Set up Gmail", "https://chatgpt.com/plugins/gmail"),
            ("Browse plugins", "https://chatgpt.com/plugins"),
            ("Open ChatGPT", "https://chatgpt.com/#native")
        ] {
            let link = app.descendants(matching: .any)[url].firstMatch
            XCTAssertTrue(link.exists, label)
            XCTAssertEqual(link.label, label)
            XCTAssertTrue(link.isHittable, label)
        }
    }

    func testCreateCloseReopenAndSplit() {
        for name in ["New chat", "New chat 2", "New chat 3"] {
            app.buttons["New chat"].tap()
            assertVisible(title(name))
        }
        app.buttons["Close New chat 3"].tap()
        assertVisible(title("Field notes"))
        app.buttons["Chat navigator"].tap()
        let closed = app.buttons["navigator-New chat 3"]
        assertVisible(closed)
        closed.tap()
        assertVisible(title("New chat 3"))
        if !app.buttons["Split below"].exists { app.buttons["Commands"].tap() }
        app.buttons["Split below"].tap()
        assertVisible(title("New chat 4"))
        XCTAssertLessThan(title("New chat 3").frame.midY, title("New chat 4").frame.midY)
        app.buttons["Close New chat 4"].tap()
        XCTAssertFalse(title("New chat 4").isHittable)
    }

    func testPhoneDisplayDefaultAndCloseVisiblePane() {
        let expanded = UIDevice.current.model == "iPhone" && min(app.frame.width, app.frame.height) >= 600
        XCTAssertEqual(app.buttons["Chat zoom"].value as? String, expanded ? "two" : "one")
        if !expanded {
            app.buttons["Chat zoom"].tap()
            app.buttons["Two chats"].tap()
        }
        let left = app.buttons["Close Reading room"]
        let right = app.buttons["Close Field notes"]
        XCTAssertTrue(left.isHittable)
        XCTAssertTrue(right.isHittable)
        XCTAssertGreaterThan(left.frame.midX, title("Reading room").frame.midX)
        XCTAssertLessThan(left.frame.midX, right.frame.midX)
        XCTAssertEqual(left.frame.minY, right.frame.minY, accuracy: 1)
        capture("Chat close buttons on both panes")
        right.tap()
        XCTAssertTrue(left.isHittable)
        XCTAssertTrue(app.buttons["Close Small experiments"].isHittable)
        XCTAssertFalse(right.exists)
        app.buttons["Chat zoom"].tap()
        app.buttons["All chats"].tap()
        app.buttons["Close Sketchbook"].tap()
        assertVisible(app.buttons["thumbnail-Reading room"])
        XCTAssertFalse(app.buttons["thumbnail-Sketchbook"].exists)
    }

    func testFourChatsAndLeadingTrayOnExpandedPhone() throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        try XCTSkipUnless(UIDevice.current.model == "iPhone" && min(app.frame.width, app.frame.height) >= 600,
                          "Requires the unfolded Duo display")
        app.buttons["Chat zoom"].tap()
        app.buttons["Four chats"].tap()
        let names = ["Reading room", "Field notes", "Small experiments", "Sketchbook"]
        let cards = names.map { app.buttons["Close " + $0] }
        for card in cards { assertVisible(card) }
        XCTAssertEqual(cards[0].frame.midY, cards[1].frame.midY, accuracy: 2)
        XCTAssertEqual(cards[0].frame.midX, cards[2].frame.midX, accuracy: 2)
        XCTAssertGreaterThan(cards[3].frame.midY, cards[1].frame.midY)
        XCTAssertFalse(app.staticTexts["ThoughtStream"].exists)
        capture("Four chats on unfolded Duo")
        let originalLeft = title(names[0]).frame.minX
        app.buttons["Chat navigator"].tap()
        let row = app.buttons["navigator-Fifth chat"]
        assertVisible(row)
        XCTAssertTrue((row.value as? String)?.contains("reply 24") == true)
        for card in cards { assertVisible(card) }
        XCTAssertGreaterThan(title(names[0]).frame.minX - originalLeft, 180)
        XCTAssertLessThanOrEqual(row.frame.maxX, title(names[0]).frame.minX)
        capture("All Chats alongside four chats")
        app.buttons["Done"].tap()
        assertVisible(title(names[0]))
        XCTAssertEqual(title(names[0]).frame.minX, originalLeft, accuracy: 3)
    }

    func testModelLogsToggleFromToolbar() {
        let logs = app.buttons["Model logs"]
        assertVisible(logs)
        if logs.value as? String == "On" { logs.tap() }
        logs.tap()
        XCTAssertEqual(logs.value as? String, "On")
        XCTAssertTrue(app.staticTexts["Model activity"].exists)
        XCTAssertTrue(app.staticTexts["Searching the web…"].exists)
        capture("Model activity in chat")
        logs.tap()
        XCTAssertEqual(logs.value as? String, "Off")
        XCTAssertFalse(app.staticTexts["Model activity"].exists)
    }

    func testLandscapeThreeChatsAndRotation() {
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        app.buttons["Chat zoom"].tap()
        app.buttons["Three chats"].tap()
        assertVisible(title("Reading room"))
        assertVisible(title("Field notes"))
        assertVisible(title("Small experiments"))
        XCTAssertLessThan(title("Reading room").frame.midX, title("Field notes").frame.midX)
        XCTAssertLessThan(title("Field notes").frame.midX, title("Small experiments").frame.midX)
        capture("Three chats in landscape")
        swipe(from: 0.86, to: 0.18)
        assertVisible(title("Sketchbook"))
        XCUIDevice.shared.orientation = .portrait
        assertVisible(title("Field notes"))
        XCTAssertEqual(app.buttons["Chat zoom"].value as? String, "three")
    }

    func testWholeStripSwipesAndPinchesToAdjacentPair() {
        assertVisible(title("Reading room"))
        app.buttons["Chat zoom"].tap()
        app.buttons["One chat"].tap()
        swipe(from: 0.86, to: 0.14)
        assertVisible(title("Field notes"))
        let notes = app.scrollViews.containing(.staticText, identifier: "Field notes").firstMatch
        notes.pinch(withScale: 0.77, velocity: -1)
        assertVisible(title("Field notes"))
        assertVisible(title("Small experiments"))
        XCTAssertLessThan(title("Field notes").frame.midX, title("Small experiments").frame.midX)
        capture("Two adjacent chats")
        swipe(from: 0.91, to: 0.55)
        assertVisible(title("Sketchbook"))
        XCTAssertFalse(title("Field notes").isHittable)
        swipe(from: 0.12, to: 0.47)
        assertVisible(title("Field notes"))
        assertVisible(title("Small experiments"))
    }

    func testOverviewShowsEveryChatAndSpreadTargetsChatUnderFingers() {
        assertVisible(title("Reading room"))
        app.scrollViews.containing(.staticText, identifier: "Reading room").firstMatch.pinch(withScale: 0.46, velocity: -2)
        let names = ["Reading room", "Field notes", "Small experiments", "Sketchbook", "Fifth chat"]
        let cards = names.map { app.buttons["thumbnail-" + $0] }
        for card in cards { assertVisible(card) }
        XCTAssertGreaterThan(cards.last!.frame.midY, cards[0].frame.midY)
        XCTAssertLessThan(cards[0].frame.midX, cards[1].frame.midX)
        capture("All five chats")
        cards[3].pinch(withScale: 2, velocity: 2)
        assertVisible(title("Sketchbook"))
        XCTAssertEqual(app.buttons["Chat zoom"].value as? String, "one")
        swipe(from: 0.85, to: 0.15)
        assertVisible(title("Fifth chat"))
        let firstReply = app.staticTexts["Fifth chat reply 1"]
        assertVisible(firstReply)
        let transcript = app.scrollViews.containing(.staticText, identifier: "Fifth chat reply 1").firstMatch
        transcript.swipeUp()
        XCTAssertFalse(firstReply.isHittable)
        swipe(from: 0.15, to: 0.85)
        assertVisible(title("Sketchbook"))
    }

    func testSearchOpensMatchingMessageInLongChat() {
        app.buttons["Chat navigator"].tap()
        let search = app.textFields["Find a chat"]
        assertVisible(search)
        search.tap()
        search.typeText("reply 21")
        hideKeyboard()
        XCTAssertEqual(search.value as? String, "reply 21")
        let result = app.buttons["navigator-Fifth chat"]
        assertVisible(result)
        XCTAssertTrue((result.value as? String)?.contains("reply 21") == true)
        result.tap()
        assertVisible(app.staticTexts["Fifth chat reply 21"])
        XCTAssertFalse(app.staticTexts["Fifth chat reply 1"].isHittable)
    }

    func testNavigatorJumpsFromOverviewAndAccountFormOpens() {
        app.buttons["Chat zoom"].tap()
        app.buttons["All chats"].tap()
        app.buttons["Chat navigator"].tap()
        assertVisible(app.textFields["Find a chat"])
        app.textFields["Find a chat"].tap()
        app.textFields["Find a chat"].typeText("fifth")
        let result = app.buttons["navigator-Fifth chat"]
        assertVisible(result)
        XCTAssertFalse(app.buttons["navigator-Reading room"].exists)
        result.tap()
        assertVisible(title("Fifth chat"))
        XCTAssertEqual(app.buttons["Chat zoom"].value as? String, "one")
        app.buttons["Chat zoom"].tap()
        app.buttons["Two chats"].tap()
        assertVisible(title("Sketchbook"))
        assertVisible(title("Fifth chat"))
        let lastTranscript = app.scrollViews.containing(.staticText, identifier: "Fifth chat").firstMatch
        lastTranscript.pinch(withScale: 0.48, velocity: -1)
        assertVisible(app.buttons["thumbnail-Reading room"])
        app.buttons["thumbnail-Field notes"].tap()
        assertVisible(title("Field notes"))
        app.buttons["Agent accounts"].tap()
        XCTAssertTrue(app.secureTextFields["API key"].exists)
        XCTAssertFalse(app.buttons["Check API key"].isEnabled)
        app.secureTextFields["API key"].tap()
        app.secureTextFields["API key"].typeText("test-key")
        hideKeyboard()
        XCTAssertTrue(app.buttons["Check API key"].isEnabled)
    }
}
