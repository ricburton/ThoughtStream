import AppKit
import XCTest
@testable import ThoughtStream

final class RebalanceColumnsTests: XCTestCase {
    func testRebalanceWidthFitsFourColumnsAcrossViewport() {
        for width: CGFloat in [600, 900, 1280, 1440, 1512, 1600, 3409] {
            for inset: CGFloat in [0, 8] {
                let column = PaneLayout.rebalancedColumnWidth(viewport: NSSize(width: width, height: 700), paneInset: inset)
                XCTAssertEqual(4 * (column + 2 * inset) + 3, width, accuracy: 0.001)
            }
        }
    }

    @MainActor
    func testButtonShrinksColumnsAndPersistsAcrossResizeAndRestore() throws {
        let oldStyle = InterfaceStyle.current
        InterfaceStyle.current = .roundedPanes
        defer { InterfaceStyle.current = oldStyle }
        for count in [1, 2, 3, 4, 5, 6, 12] {
            func expectedLanes(in canvas: PaneCanvasController) -> CGFloat {
                canvas.usesTwoColumnViewport ? CGFloat(min(count, 2)) : (count == 2 ? 2 : 4)
            }
            func expectedWidth(in canvas: PaneCanvasController) -> CGFloat {
                let lanes = expectedLanes(in: canvas)
                return (canvas.viewport.width - (lanes - 1)) / lanes - 2 * PaneSurface.inset
            }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = WorkspaceStateStore(url: root.appendingPathComponent("workspace.json"))
            let sessions = (0..<count).map { Session(project: root, title: "Chat \($0)", storageRoot: root) }
            let workspace = WorkspaceWindow(restoredSessions: sessions, stateStore: store)
            let window = try XCTUnwrap(workspace.window)
            defer { workspace.stopAll(); window.close() }
            window.setContentSize(NSSize(width: 1800, height: 1000))
            let content = try XCTUnwrap(window.contentView)
            content.layoutSubtreeIfNeeded()
            func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
            func controllers(_ controller: NSViewController) -> [NSViewController] {
                [controller] + controller.children.flatMap(controllers)
            }
            let buttons = views(content).compactMap { $0 as? AddPaneButton }
            let settings = try XCTUnwrap(buttons.first { $0.title == "Settings" })
            let button = try XCTUnwrap(buttons.first { $0.title == "Rebalance" })
            // Rebalance opens the view section, set apart from the app section that Settings closes.
            XCTAssertEqual(button.frame.minX, settings.frame.maxX + WorkspaceHeaderRow.sectionSpacing, accuracy: 0.5)
            XCTAssertEqual(button.frame.minY, settings.frame.minY, accuracy: 0.5)
            XCTAssertEqual(button.symbolName, "rectangle.split.3x1")
            XCTAssertNotNil(NSImage(systemSymbolName: button.symbolName, accessibilityDescription: nil))
            XCTAssertTrue(button.isEnabled)
            let canvas = try XCTUnwrap(window.contentViewController.map(controllers)?.compactMap { $0 as? PaneCanvasController }.first)
            let columns = try XCTUnwrap(window.contentViewController).children.flatMap(controllers).compactMap { $0 as? ChatColumn }
            columns.first?.prompt.string = "Keep this draft"
            let originalWindow = window.frame
            button.performClick(nil)
            for _ in 0..<3 { canvas.fit(); content.layoutSubtreeIfNeeded() }
            XCTAssertEqual(columns.count, count)
            for column in columns { XCTAssertEqual(column.view.frame.width, expectedWidth(in: canvas), accuracy: 1) }
            XCTAssertEqual(columns.first?.prompt.string, "Keep this draft")
            XCTAssertEqual(window.frame, originalWindow)
            XCTAssertEqual(canvas.overflows.horizontal, CGFloat(count) > expectedLanes(in: canvas))
            window.setContentSize(NSSize(width: 900, height: 900))
            content.layoutSubtreeIfNeeded()
            canvas.fit()
            for column in columns { XCTAssertEqual(column.view.frame.width, expectedWidth(in: canvas), accuracy: 1) }
            XCTAssertEqual(canvas.overflows.horizontal, CGFloat(count) > expectedLanes(in: canvas))
            if count == 3 {
                let header = try XCTUnwrap(button.superview)
                let bitmap = try XCTUnwrap(header.bitmapImageRepForCachingDisplay(in: header.bounds))
                header.cacheDisplay(in: header.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: "/tmp/thoughtstream-rebalance-header.png"))
            }
            workspace.stopAll(); store.flush()
            let restored = WorkspaceWindow(restoredSessions: sessions, stateStore: store)
            defer { restored.stopAll(); restored.window?.close() }
            restored.window?.setContentSize(NSSize(width: 1800, height: 1000))
            restored.window?.contentView?.layoutSubtreeIfNeeded()
            let restoredColumns = restored.window?.contentViewController.map(controllers)?.compactMap { $0 as? ChatColumn } ?? []
            XCTAssertEqual(restoredColumns.count, count)
            let restoredCanvas = try XCTUnwrap(restored.window?.contentViewController.map(controllers)?.compactMap { $0 as? PaneCanvasController }.first)
            for column in restoredColumns {
                XCTAssertEqual(column.view.frame.width, expectedWidth(in: restoredCanvas), accuracy: 1)
            }
        }
    }

    @MainActor
    func testTwoTabsRebalanceToEqualHalvesAfterExpansion() throws {
        let oldStyle = InterfaceStyle.current
        defer { InterfaceStyle.current = oldStyle }
        for style in [InterfaceStyle.standard, .roundedPanes] {
            InterfaceStyle.current = style
            let ids = [UUID(), UUID()]
            let columns = ids.map { ChatColumn(id: $0) }
            let layout = PaneLayoutController(layout: .split(vertical: true, fraction: 0.3,
                first: .pane(ids[0]), second: .pane(ids[1])),
                columns: Dictionary(uniqueKeysWithValues: columns.map { ($0.columnID, $0) }),
                configureHost: { _, _ in }, resized: {})
            let canvas = PaneCanvasController()
            let window = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentViewController = canvas
            window.setContentSize(NSSize(width: 1800, height: 1000))
            canvas.setLayout(layout)
            canvas.usesCompactColumnSizing = true
            canvas.hasCustomSizing = true
            canvas.minimumCanvasSize.width = layout.preserveWidths([ids[0]: 700, ids[1]: 1700])
            canvas.fit()
            XCTAssertTrue(canvas.overflows.horizontal)

            canvas.shrinkColumnsToMinimum()
            for width: CGFloat in [1800, 900, 320] {
                window.setContentSize(NSSize(width: width, height: 1000))
                window.contentView?.layoutSubtreeIfNeeded()
                canvas.fit()
                let frames = layout.paneViews.map { layout.view.convert($0.bounds, from: $0) }
                assertEqualPaneWidths(frames.map(\.width), filling: canvas.viewport.width, in: window)
                XCTAssertEqual(frames[1].minX - frames[0].maxX, 1, accuracy: 0.001)
                XCTAssertEqual(frames[0].minX, 0, accuracy: 0.5)
                XCTAssertEqual(frames[1].maxX, canvas.viewport.width, accuracy: 0.5)
                XCTAssertFalse(canvas.overflows.horizontal)
                XCTAssertTrue(canvas.horizontalNavigation.isHidden)
            }
        }
    }

    @MainActor
    func testRebalancePreservesStackHeights() throws {
        let ids = (0..<4).map { _ in UUID() }
        let model = PaneLayout.split(vertical: false, fraction: 0.35,
            first: .split(vertical: true, fraction: 0.7, first: .pane(ids[0]), second: .pane(ids[1])),
            second: .split(vertical: true, fraction: 0.6, first: .pane(ids[2]), second: .pane(ids[3])))
        let columns = ids.map { ChatColumn(id: $0) }
        let layout = PaneLayoutController(layout: model,
            columns: Dictionary(uniqueKeysWithValues: columns.map { ($0.columnID, $0) }),
            configureHost: { _, _ in }, resized: {})
        let canvas = PaneCanvasController()
        let window = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentViewController = canvas
        window.setContentSize(NSSize(width: 1800, height: 1000))
        canvas.setLayout(layout)
        window.contentView?.layoutSubtreeIfNeeded()
        let heights = columns.map { $0.view.frame.height }
        canvas.shrinkColumnsToMinimum()
        for (column, height) in zip(columns, heights) {
            let inset = InterfaceStyle.hasRoundedPanes ? PaneSurface.inset : 0
            XCTAssertEqual(column.view.frame.width, (canvas.viewport.width - 3) / 4 - 2 * inset, accuracy: 1)
            XCTAssertEqual(column.view.frame.height, height, accuracy: 1)
        }
    }
}
