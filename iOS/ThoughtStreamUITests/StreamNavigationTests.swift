import XCTest

final class StreamNavigationTests: XCTestCase {
    func testPinchShowsFourChatsAndEveryPaneCanSwipeToAnAlreadyVisibleChat() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-preview-fixture", "-overview-fixture"]
        app.launch()
        let first = app.staticTexts["Reading room"]
        let second = app.staticTexts["Field notes"]
        let third = app.staticTexts["Small experiments"]
        let fourth = app.staticTexts["Sketchbook"]
        let fifth = app.staticTexts["Fifth chat"]
        XCTAssertTrue(first.waitForExistence(timeout: 8))
        let transcript = app.scrollViews.containing(.staticText, identifier: "Reading room").firstMatch
        transcript.pinch(withScale: 0.5, velocity: -2)
        XCTAssertTrue(fourth.waitForExistence(timeout: 4))
        XCTAssertLessThan(first.frame.midX, second.frame.midX)
        XCTAssertLessThan(first.frame.midY, third.frame.midY)
        let preview = XCTAttachment(screenshot: app.screenshot())
        preview.name = "Four chats"
        preview.lifetime = .keepAlways
        add(preview)

        func swipe(from x: Double, to end: Double, y: Double) {
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
            start.press(forDuration: 0.03, thenDragTo:
                app.coordinate(withNormalizedOffset: CGVector(dx: end, dy: y)))
        }
        swipe(from: 0.44, to: 0.07, y: 0.28)
        let swapped = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            second.exists && first.exists && second.frame.midX < first.frame.midX
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [swapped], timeout: 4), .completed)
        swipe(from: 0.93, to: 0.55, y: 0.72)
        XCTAssertTrue(fifth.waitForExistence(timeout: 4))
        let fifthTranscript = app.scrollViews.containing(.staticText, identifier: "Fifth chat").firstMatch
        let firstReply = app.staticTexts["Fifth chat reply 1"]
        XCTAssertTrue(firstReply.isHittable)
        fifthTranscript.swipeUp()
        XCTAssertFalse(firstReply.isHittable)
        XCTAssertTrue(third.isHittable)
        swipe(from: 0.55, to: 0.93, y: 0.72)
        XCTAssertTrue(fourth.waitForExistence(timeout: 4))
        let lowerRight = app.scrollViews.containing(.staticText, identifier: "Sketchbook").firstMatch
        lowerRight.pinch(withScale: 1.8, velocity: 2)
        XCTAssertTrue(app.buttons["Show two streams"].waitForExistence(timeout: 4))
        XCTAssertTrue(fourth.isHittable)
    }

    func testPanesSwipeIndependentlyAndAccountFormOpens() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-preview-fixture"]
        app.launch()
        let reading = app.staticTexts["Reading room"]
        let notes = app.staticTexts["Field notes"]
        let experiments = app.staticTexts["Small experiments"]
        XCTAssertTrue(reading.waitForExistence(timeout: 8))
        let leading = app.coordinate(withNormalizedOffset: CGVector(dx: 0.17, dy: 0.42))
        let trailing = app.coordinate(withNormalizedOffset: CGVector(dx: 0.83, dy: 0.42))
        trailing.press(forDuration: 0.03, thenDragTo: leading)
        XCTAssertTrue(notes.waitForExistence(timeout: 3))
        leading.press(forDuration: 0.03, thenDragTo: trailing)
        XCTAssertTrue(reading.waitForExistence(timeout: 3))
        app.buttons["Show two streams"].tap()
        XCTAssertTrue(notes.waitForExistence(timeout: 3))
        XCTAssertLessThan(reading.frame.midX, notes.frame.midX)
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.48))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.54, dy: 0.48))
        start.press(forDuration: 0.03, thenDragTo: end)
        XCTAssertTrue(experiments.waitForExistence(timeout: 4))
        XCTAssertTrue(reading.isHittable)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Two streams"
        attachment.lifetime = .keepAlways
        add(attachment)
        app.buttons["Show one stream"].tap()
        XCTAssertTrue(reading.isHittable)
        app.buttons["Agent accounts"].tap()
        XCTAssertTrue(app.secureTextFields["API key"].exists)
        XCTAssertFalse(app.buttons["Check API key"].isEnabled)
        app.secureTextFields["API key"].tap()
        app.secureTextFields["API key"].typeText("test-key")
        XCTAssertTrue(app.buttons["Check API key"].isEnabled)
    }
}
