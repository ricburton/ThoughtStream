import AppKit
import XCTest
@testable import ThoughtStream

/// A narrower window keeps chat widths and scrolls the pane area sideways.
final class WindowNarrowingTests: XCTestCase {
    @MainActor
    private func makeCanvas(columns count: Int, width: CGFloat, visible: Bool = true)
        -> (canvas: PaneCanvasController, layout: PaneLayoutController, window: NSWindow) {
        let columns = (0..<count).map { _ in ChatColumn() }
        let model = count == 1 ? PaneLayout.pane(columns[0].columnID)
            : PaneLayout.arranged(columns.map(\.columnID), as: .columns)!
        let layout = PaneLayoutController(layout: model,
            columns: Dictionary(uniqueKeysWithValues: columns.map { ($0.columnID, $0) }),
            configureHost: { _, _ in }, resized: {})
        let canvas = PaneCanvasController()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 800),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = canvas
        window.setContentSize(NSSize(width: width, height: 800))
        canvas.setLayout(layout)
        if visible { window.orderFront(nil) }
        window.contentView?.layoutSubtreeIfNeeded()
        canvas.fit()
        return (canvas, layout, window)
    }

    @MainActor
    private func resize(_ window: NSWindow, _ canvas: PaneCanvasController, to width: CGFloat) {
        window.setContentSize(NSSize(width: width, height: 800))
        window.contentView?.layoutSubtreeIfNeeded()
        for _ in 0..<3 { canvas.fit() }
    }

    @MainActor
    private func widths(_ layout: PaneLayoutController) -> [CGFloat] { layout.paneViews.map(\.frame.width) }

    @MainActor
    private func assertWidths(_ layout: PaneLayoutController, in canvas: PaneCanvasController,
                              held: [CGFloat], file: StaticString = #filePath, line: UInt = #line) {
        let lanes = CGFloat(min(2, layout.columnCount))
        let halfScreenWidth = (canvas.viewport.width - (lanes - 1)) / lanes
        for (now, before) in zip(widths(layout), held) {
            XCTAssertEqual(now, canvas.usesTwoColumnViewport ? halfScreenWidth : before,
                           accuracy: 0.5, file: file, line: line)
        }
    }

    @MainActor
    func testNarrowerWindowKeepsColumnWidthsAndScrolls() throws {
        let originalStyle = InterfaceStyle.current
        defer { InterfaceStyle.current = originalStyle }
        for style in [InterfaceStyle.standard, .roundedPanes] {
            InterfaceStyle.current = style
            for count in [3, 7] {
                let (canvas, layout, window) = makeCanvas(columns: count, width: 1800)
                defer { window.close() }
                try XCTSkipUnless(window.isVisible, "Needs a window on screen")
                let original = widths(layout)
                let originalCanvas = canvas.canvasSize.width
                XCTAssertEqual(canvas.overflows.horizontal, count > 5)

                for width: CGFloat in [1500, 1000, 700] {
                    resize(window, canvas, to: width)
                    XCTAssertEqual(canvas.viewport.width, width, accuracy: 0.5)
                    assertWidths(layout, in: canvas, held: original)
                    let expectedCanvas = canvas.usesTwoColumnViewport
                        ? ceil(CGFloat(count) * (width - 1) / 2 + CGFloat(count - 1)) : originalCanvas
                    XCTAssertEqual(canvas.canvasSize.width, expectedCanvas, accuracy: 0.5)
                    XCTAssertTrue(canvas.overflows.horizontal)
                    XCTAssertFalse(canvas.horizontalNavigation.isHidden)
                }
                // Every chat is still reachable by scrolling sideways.
                canvas.reveal(try XCTUnwrap(layout.paneViews.last), animated: false)
                XCTAssertEqual(canvas.visibleRect.maxX, canvas.canvasSize.width, accuracy: 0.5)
                XCTAssertTrue(canvas.scrollSideways(by: 60, over: layout.paneViews.last))

                // Back at the old size nothing has moved, and the hold is over.
                resize(window, canvas, to: 1800)
                assertWidths(layout, in: canvas, held: original)
                XCTAssertEqual(canvas.overflows.horizontal, count > 5)
                XCTAssertEqual(canvas.heldLayoutWidth, 0)

                // A wider window still gives every chat more room, and that is kept too.
                resize(window, canvas, to: 2400)
                let wider = widths(layout)
                for (now, before) in zip(wider, original) { XCTAssertGreaterThan(now, before + 50) }
                resize(window, canvas, to: 1300)
                assertWidths(layout, in: canvas, held: wider)

                // Rebalance sizes the columns for the window as it is now.
                canvas.shrinkColumnsToMinimum()
                XCTAssertEqual(canvas.heldLayoutWidth, 0)
                let inset = InterfaceStyle.hasRoundedPanes ? PaneSurface.inset : 0
                for width in widths(layout) { XCTAssertEqual(width, (1300 - 3) / 4, accuracy: 1 + 2 * inset) }
                XCTAssertEqual(canvas.overflows.horizontal, count > 4)
            }
        }
    }

    @MainActor
    func testRebalancedColumnsAlsoHoldTheirWidth() throws {
        let (canvas, layout, window) = makeCanvas(columns: 3, width: 1800)
        defer { window.close() }
        try XCTSkipUnless(window.isVisible, "Needs a window on screen")
        canvas.shrinkColumnsToMinimum()
        let compact = widths(layout)
        XCTAssertFalse(canvas.overflows.horizontal)
        resize(window, canvas, to: 900)
        assertWidths(layout, in: canvas, held: compact)
        XCTAssertTrue(canvas.overflows.horizontal)
        resize(window, canvas, to: 1800)
        assertWidths(layout, in: canvas, held: compact)
        XCTAssertFalse(canvas.overflows.horizontal)
    }

    @MainActor
    func testSingleChatFollowsWindowAndNoChatOutgrowsIt() throws {
        let (single, singleLayout, singleWindow) = makeCanvas(columns: 1, width: 1800)
        defer { singleWindow.close() }
        try XCTSkipUnless(singleWindow.isVisible, "Needs a window on screen")
        resize(singleWindow, single, to: 900)
        XCTAssertEqual(widths(singleLayout)[0], 900, accuracy: 0.5)
        XCTAssertFalse(single.overflows.horizontal)
        XCTAssertEqual(single.heldLayoutWidth, 0)

        // Half-screen fits two chats; wider windows preserve their previous widths.
        let (canvas, layout, window) = makeCanvas(columns: 2, width: 1800)
        defer { window.close() }
        let original = widths(layout)
        resize(window, canvas, to: 1000)
        assertWidths(layout, in: canvas, held: original)
        resize(window, canvas, to: 600)
        for width in widths(layout) {
            XCTAssertEqual(width, canvas.usesTwoColumnViewport ? 299.5 : 600, accuracy: 1)
            XCTAssertLessThanOrEqual(width, 600)
        }
        XCTAssertEqual(canvas.overflows.horizontal, !canvas.usesTwoColumnViewport)
        resize(window, canvas, to: 1000)
        assertWidths(layout, in: canvas, held: original)
    }

    @MainActor
    func testOnlyTheWindowHoldsWidths() throws {
        // A window that is not on screen yet is still being restored.
        let (hidden, hiddenLayout, hiddenWindow) = makeCanvas(columns: 3, width: 1800, visible: false)
        defer { hiddenWindow.close() }
        resize(hiddenWindow, hidden, to: 1000)
        if hidden.usesTwoColumnViewport {
            assertWidths(hiddenLayout, in: hidden, held: Array(repeating: (1000 - 2) / 3, count: 3))
        } else {
            assertEqualPaneWidths(widths(hiddenLayout), filling: 1000, in: hiddenWindow)
        }
        XCTAssertEqual(hidden.overflows.horizontal, hidden.usesTwoColumnViewport)

        // A pane area narrowed inside an unchanged window, as by the sidebar, reflows.
        let columns = (0..<3).map { _ in ChatColumn() }
        let layout = PaneLayoutController(layout: PaneLayout.arranged(columns.map(\.columnID), as: .columns)!,
            columns: Dictionary(uniqueKeysWithValues: columns.map { ($0.columnID, $0) }),
            configureHost: { _, _ in }, resized: {})
        let canvas = PaneCanvasController()
        let container = NSViewController()
        container.view = NSView(frame: NSRect(x: 0, y: 0, width: 1800, height: 800))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1800, height: 800),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentViewController = container
        window.setContentSize(NSSize(width: 1800, height: 800))
        container.addChild(canvas)
        canvas.view.autoresizingMask = []
        canvas.view.frame = NSRect(x: 0, y: 0, width: 1800, height: 800)
        container.view.addSubview(canvas.view)
        canvas.setLayout(layout)
        window.orderFront(nil)
        try XCTSkipUnless(window.isVisible, "Needs a window on screen")
        canvas.view.layoutSubtreeIfNeeded()
        canvas.fit()
        canvas.view.frame = NSRect(x: 800, y: 0, width: 1000, height: 800)
        canvas.view.layoutSubtreeIfNeeded()
        for _ in 0..<3 { canvas.fit() }
        assertEqualPaneWidths(widths(layout), filling: 1000, in: window)
        XCTAssertFalse(canvas.overflows.horizontal)
    }

    @MainActor
    func testLeavingFullScreenReturnsToEarlierLayout() throws {
        let (canvas, layout, window) = makeCanvas(columns: 3, width: 1200)
        defer { window.close() }
        try XCTSkipUnless(window.isVisible, "Needs a window on screen")
        let original = widths(layout)
        canvas.windowWillEnterFullScreen()
        resize(window, canvas, to: 2400)
        canvas.windowWillExitFullScreen()
        resize(window, canvas, to: 1200)
        canvas.windowDidExitFullScreen()
        assertWidths(layout, in: canvas, held: original)
        XCTAssertFalse(canvas.overflows.horizontal)
        // Ordinary narrowing holds again afterwards.
        resize(window, canvas, to: 900)
        assertWidths(layout, in: canvas, held: original)
        XCTAssertTrue(canvas.overflows.horizontal)
    }

    @MainActor
    func testWorkspaceKeepsHeldWidthsAcrossRestore() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = WorkspaceStateStore(url: root.appendingPathComponent("workspace.json"))
        let sessions = (0..<3).map { Session(project: root, title: "Chat \($0)", storageRoot: root) }
        func controllers(_ controller: NSViewController) -> [NSViewController] {
            [controller] + controller.children.flatMap(controllers)
        }
        func parts(_ workspace: WorkspaceWindow) throws -> (PaneCanvasController, [ChatColumn]) {
            let all = controllers(try XCTUnwrap(workspace.window?.contentViewController))
            return (try XCTUnwrap(all.compactMap { $0 as? PaneCanvasController }.first), all.compactMap { $0 as? ChatColumn })
        }
        let workspace = WorkspaceWindow(restoredSessions: sessions, stateStore: store)
        let window = try XCTUnwrap(workspace.window)
        defer { workspace.stopAll(); window.close() }
        window.setContentSize(NSSize(width: paneTestWindowWidth(atLeast: 1400), height: 800))
        window.orderFront(nil)
        try XCTSkipUnless(window.isVisible, "Needs a window on screen")
        window.contentView?.layoutSubtreeIfNeeded()
        let (canvas, columns) = try parts(workspace)
        canvas.fit()
        XCTAssertEqual(columns.count, 3)
        XCTAssertFalse(canvas.overflows.horizontal)
        let original = columns.map(\.view.frame.width)

        window.setContentSize(NSSize(width: 1000, height: 800))
        window.contentView?.layoutSubtreeIfNeeded()
        canvas.fit()
        let inset = InterfaceStyle.hasRoundedPanes ? 2 * PaneSurface.inset : 0
        for (column, before) in zip(columns, original) {
            let expected = canvas.usesTwoColumnViewport ? (canvas.viewport.width - 1) / 2 - inset : before
            XCTAssertEqual(column.view.frame.width, expected, accuracy: 0.5)
        }
        XCTAssertTrue(canvas.overflows.horizontal)

        workspace.stopAll(); store.flush()
        let restored = WorkspaceWindow(restoredSessions: sessions, stateStore: store)
        defer { restored.stopAll(); restored.window?.close() }
        restored.window?.setContentSize(NSSize(width: 1000, height: 800))
        restored.window?.contentView?.layoutSubtreeIfNeeded()
        let (restoredCanvas, restoredColumns) = try parts(restored)
        restoredCanvas.fit()
        XCTAssertEqual(restoredColumns.count, 3)
        for (column, before) in zip(restoredColumns, original) {
            let expected = restoredCanvas.usesTwoColumnViewport ? (restoredCanvas.viewport.width - 1) / 2 - inset : before
            XCTAssertEqual(column.view.frame.width, expected, accuracy: 0.5)
        }
        XCTAssertTrue(restoredCanvas.overflows.horizontal)

        // Rebalance keeps half-screen at two columns and clears the old width hold.
        restored.balancePanes(nil)
        restored.window?.contentView?.layoutSubtreeIfNeeded()
        restoredCanvas.fit()
        XCTAssertEqual(restoredCanvas.overflows.horizontal, restoredCanvas.usesTwoColumnViewport)
        XCTAssertEqual(restoredCanvas.heldLayoutWidth, 0)
    }
}
