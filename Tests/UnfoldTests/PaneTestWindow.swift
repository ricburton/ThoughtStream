import AppKit
import XCTest

/// Use this for workspaces that need more than two visible columns or
/// unequal widths. AppKit can place a new window on a secondary display.
/// HalfScreenPaneTests exercises the separate two-column sizing mode.
@MainActor
func paneTestWindowWidth(atLeast minimum: CGFloat) -> CGFloat {
    let widest = NSScreen.screens.map { $0.visibleFrame.width }.max() ?? 0
    return max(minimum, widest / 2 + 100)
}

/// A 1× display cannot split 1799 pixels into identical halves. Check the
/// nearest whole pixels and the entire row, including the one-point dividers.
@MainActor
func assertEqualPaneWidths(_ widths: [CGFloat], filling total: CGFloat, in window: NSWindow,
                           file: StaticString = #filePath, line: UInt = #line) {
    guard !widths.isEmpty else { return XCTFail("No panes", file: file, line: line) }
    let available = total - CGFloat(widths.count - 1)
    let scale = window.backingScaleFactor
    let pixels = available * scale / CGFloat(widths.count)
    for width in widths {
        let actual = width * scale
        XCTAssertTrue(abs(actual - floor(pixels)) < 0.001 || abs(actual - ceil(pixels)) < 0.001,
                      "Uneven pane width of \(actual) pixels for a share of \(pixels)", file: file, line: line)
    }
    XCTAssertEqual(widths.reduce(0, +), available, accuracy: 0.001, file: file, line: line)
}
