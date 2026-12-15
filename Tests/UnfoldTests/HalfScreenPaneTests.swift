import AppKit
import XCTest
@testable import ThoughtStream

final class HalfScreenPaneTests: XCTestCase {
    @MainActor
    func testHalfScreenShowsTwoChatsAndScrollsToEveryOtherChat() throws {
        let oldStyle = InterfaceStyle.current
        defer { InterfaceStyle.current = oldStyle }
        let screen = try XCTUnwrap(NSScreen.main)
        let halfWidth = screen.visibleFrame.width / 2
        for style in [InterfaceStyle.standard, .roundedPanes] {
            InterfaceStyle.current = style
            for count in [1, 2, 3, 7] {
                let columns = (0..<count).map { _ in ChatColumn() }
                let layout = PaneLayoutController(
                    layout: PaneLayout.arranged(columns.map(\.columnID), as: .columns)!,
                    columns: Dictionary(uniqueKeysWithValues: columns.map { ($0.columnID, $0) }),
                    configureHost: { _, _ in }, resized: {})
                let canvas = PaneCanvasController()
                let window = NSWindow(contentRect: NSRect(origin: screen.visibleFrame.origin,
                    size: NSSize(width: halfWidth, height: 700)),
                    styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                window.contentViewController = canvas
                window.setContentSize(NSSize(width: halfWidth, height: 700))
                canvas.setLayout(layout)
                window.contentView?.layoutSubtreeIfNeeded()
                canvas.fit()

                func checkTwoColumns(file: StaticString = #filePath, line: UInt = #line) {
                    XCTAssertTrue(canvas.usesTwoColumnViewport, file: file, line: line)
                    let lanes = CGFloat(min(count, 2))
                    let expected = (canvas.viewport.width - (lanes - 1)) / lanes
                    for pane in layout.paneViews {
                        XCTAssertEqual(pane.frame.width, expected, accuracy: 0.5, file: file, line: line)
                    }
                    XCTAssertEqual(canvas.overflows.horizontal, count > 2, file: file, line: line)
                    XCTAssertEqual(canvas.horizontalNavigation.isHidden, count <= 2, file: file, line: line)
                }

                // Restoring directly into half-screen must not require a prior resize.
                checkTwoColumns()
                // Resizing down from a wider layout must use the same two-column width.
                window.setContentSize(NSSize(width: screen.visibleFrame.width, height: 700))
                window.contentView?.layoutSubtreeIfNeeded()
                canvas.fit()
                canvas.heldLayoutWidth = screen.visibleFrame.width
                window.setContentSize(NSSize(width: halfWidth, height: 700))
                window.contentView?.layoutSubtreeIfNeeded()
                canvas.fit()
                checkTwoColumns()
                canvas.shrinkColumnsToMinimum()
                checkTwoColumns()

                for pane in layout.paneViews {
                    canvas.reveal(pane, animated: false)
                    let rect = layout.view.convert(pane.bounds, from: pane)
                    XCTAssertGreaterThanOrEqual(rect.minX, canvas.visibleRect.minX - 0.5)
                    XCTAssertLessThanOrEqual(rect.maxX, canvas.visibleRect.maxX + 0.5)
                }
                if count > 2 {
                    XCTAssertTrue(canvas.scrollSideways(by: 60, over: columns.last!.view))
                    XCTAssertLessThan(canvas.visibleRect.maxX, canvas.canvasSize.width)
                }
            }
        }
    }
}
