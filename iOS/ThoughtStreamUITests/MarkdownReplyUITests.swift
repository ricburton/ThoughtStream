import XCTest

final class MarkdownReplyUITests: XCTestCase {
    func testFormattedReplyOpensItsMarkdownLink() {
        let app = XCUIApplication()
        app.launchArguments = ["-preview-fixture", "-markdown-fixture"]
        app.launch()

        XCTAssertTrue(app.staticTexts["Reading notes"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["A short reading list."].exists)
        let destination = app.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@", "Open example")
        ).firstMatch
        XCTAssertTrue(destination.waitForExistence(timeout: 5))
        destination.tap()
        let browser = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        XCTAssertTrue(browser.wait(for: .runningForeground, timeout: 10))
    }
}
