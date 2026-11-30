import XCTest

final class StreamNavigationTests: XCTestCase {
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
