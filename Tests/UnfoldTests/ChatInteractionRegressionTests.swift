import AppKit
import XCTest
@testable import ThoughtStream

/// Structural checks for the hot paths. Keep wall-clock measurements in
/// ChatInteractionPerformanceTests so a busy build machine can run these.
@MainActor
final class ChatInteractionRegressionTests: XCTestCase {
    private func withWorkspace(count: Int, _ body: (WorkspaceWindow, PaneCanvasController, WorkspaceStateStore) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let sessions = (0..<count).map { Session(project: root, title: "Chat \($0)", storageRoot: root) }
        let regions = sessions.map { ChatRegionState(id: UUID(), session: $0.id) }
        let state = ProjectViewState(regions: regions, layout: .arranged(regions.map(\.id), as: .columns),
                                     focusedPane: regions.first?.id)
        let drafts = Dictionary(uniqueKeysWithValues: sessions.enumerated().map { ($1.id, "Draft \($0)") })
        let store = WorkspaceStateStore(url: root.appendingPathComponent("workspace.json"))
        store.save(WorkspaceSnapshot(drafts: drafts, selectedProject: root.path, projects: [root.path: state]))
        store.flush()
        let workspace = WorkspaceWindow(restoredSessions: sessions, stateStore: store)
        let window = try XCTUnwrap(workspace.window)
        defer { workspace.stopAll(); window.close() }
        window.setContentSize(NSSize(width: paneTestWindowWidth(atLeast: 1500), height: 920))
        window.contentView?.layoutSubtreeIfNeeded()
        func canvas(_ controller: NSViewController) -> PaneCanvasController? {
            controller as? PaneCanvasController ?? controller.children.lazy.compactMap(canvas).first
        }
        let area = try XCTUnwrap(window.contentViewController.flatMap(canvas))
        area.fit()
        try body(workspace, area, store)
    }

    private func columns(_ root: NSViewController) -> [ChatColumn] {
        if let column = root as? ChatColumn { return [column] }
        return root.children.flatMap(columns)
    }

    func testDismissedChatsReleaseControllersAndTextViews() throws {
        try withWorkspace(count: 4) { workspace, canvas, _ in
            let layout = try XCTUnwrap(canvas.layout)
            let original = Set(layout.snapshot.ids)
            final class Reference {
                weak var object: AnyObject?
                init(_ object: AnyObject) { self.object = object }
            }
            var released: [Reference] = []
            for _ in 0..<6 {
                try autoreleasepool {
                    workspace.newChat(nil)
                    let new = try XCTUnwrap(columns(layout).first { !original.contains($0.columnID) })
                    released.append(Reference(new))
                    released.append(Reference(new.stream))
                    released.append(Reference(new.conversation.transcript))
                    released.append(Reference(new.prompt))
                    workspace.closePane(new)
                }
            }
            let deadline = Date().addingTimeInterval(2)
            while released.contains(where: { $0.object != nil }), Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            }
            XCTAssertTrue(released.compactMap(\.object).isEmpty,
                          "A closed pane still owns \(released.compactMap(\.object).map { String(describing: type(of: $0)) })")
        }
    }

    func testDismissingAndMovingOutOfNestedSplitsMergeTheSurvivingRowInPlace() throws {
        for count in [1, 4] {
            try withWorkspace(count: count) { workspace, canvas, _ in
                let layout = try XCTUnwrap(canvas.layout)
                let panes = columns(layout)
                let initialIDs = panes.map(\.columnID)
                let target = panes[0]
                let last = try XCTUnwrap(panes.last)
                let host = try XCTUnwrap(last.view.superview)
                for move in [false, true] {
                    workspace.splitPane(target, side: .bottom)
                    let bottom = try XCTUnwrap(columns(layout).first { !initialIDs.contains($0.columnID) })
                    workspace.splitPane(target, side: .right)
                    let right = try XCTUnwrap(columns(layout).first { !initialIDs.contains($0.columnID) && $0 !== bottom })
                    let targetHost = try XCTUnwrap(target.view.superview)
                    let rightHost = try XCTUnwrap(right.view.superview)
                    let before = layout.layoutRevision
                    if move {
                        let payload = ChatTabDrag(sessionID: try XCTUnwrap(bottom.session).id, columnID: bottom.columnID)
                        XCTAssertTrue(workspace.dropTab(payload, on: .right, in: right))
                    } else { workspace.closePane(bottom) }
                    XCTAssertTrue(canvas.layout === layout)
                    XCTAssertEqual(layout.layoutRevision, before + 1)
                    let row = [target, right] + (move ? [bottom] : []) + panes.dropFirst()
                    XCTAssertEqual(layout.snapshot.ids, row.map(\.columnID))
                    XCTAssertEqual(columns(layout), Array(row))
                    XCTAssertEqual(layout.splitView?.arrangedSubviews, layout.paneViews)
                    XCTAssertTrue(layout.splitView?.isVertical == true)
                    XCTAssertTrue(target.view.superview === targetHost)
                    XCTAssertTrue(right.view.superview === rightHost)
                    XCTAssertTrue(last.view.superview === host)
                    XCTAssertEqual(target.draft, "Draft 0")
                    if move { workspace.closePane(bottom) }
                    workspace.closePane(right)
                    XCTAssertEqual(layout.snapshot.ids, initialIDs)
                    XCTAssertTrue(canvas.layout === layout)
                }
                if count == 1 { XCTAssertFalse(layout.removePane(target.columnID)) }
            }
        }
    }

    func testChangingTextScaleKeepsTheSelectedActivityAndVisibleRow() throws {
        let pane = StreamPane()
        let window = NSWindow(contentViewController: pane)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.setContentSize(NSSize(width: 460, height: 600))
        let text = (0..<60).map { "Line \($0) of an active conversation" }.joined(separator: "\n")
        pane.replace([StreamRecord(kind: "Agent", text: text)])
        pane.view.layoutSubtreeIfNeeded()
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let table = try XCTUnwrap(descendants(pane.view).compactMap { $0 as? NSTableView }
            .first { $0.accessibilityLabel() == "Native conversation and live activity" })
        let scroll = try XCTUnwrap(table.enclosingScrollView as? NativeFeedScrollView)
        let row = try XCTUnwrap(table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NativeFeedRow)
        let field = try XCTUnwrap(descendants(row).compactMap { $0 as? NativeFeedTextView }.first { $0.string.contains("Line 25") })
        let range = (field.string as NSString).range(of: "Line 25")
        XCTAssertNotEqual(range.location, NSNotFound)
        scroll.onScrollUp?()
        XCTAssertTrue(window.makeFirstResponder(field))
        field.setSelectedRange(range)
        field.scrollRangeToVisible(range)
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        let initial = try XCTUnwrap(field.textStorage?.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont)
        for density in [PaneDensity.Width.compact, .tiny, .regular] {
            pane.setDensity(PaneDensity(width: density))
            pane.view.layoutSubtreeIfNeeded()
            XCTAssertTrue(table.view(atColumn: 0, row: 0, makeIfNecessary: false) === row)
            XCTAssertTrue(field.isDescendant(of: table))
            XCTAssertTrue(window.firstResponder === field)
            XCTAssertEqual(field.selectedRange(), range)
            let current = try XCTUnwrap(field.textStorage?.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont)
            if density == .regular { XCTAssertEqual(current.pointSize, initial.pointSize) }
            else { XCTAssertLessThan(current.pointSize, initial.pointSize) }
        }
    }

    func testOpeningLongHistoriesLimitsInitialWorkForBothShortAndLargeMessages() {
        let short = (0..<500).map { StreamRecord(kind: "Agent", text: "Reply \($0)") }
        let large = (0..<60).map {
            StreamRecord(kind: "Agent", text: "Reply \($0)" + String(repeating: "Paragraph. ", count: 300))
        }
        for messages in [short, large] {
            let start = ConversationView.tailStart(messages)
            XCTAssertGreaterThan(start, 0)
            XCTAssertLessThanOrEqual(messages.count - start, 40)
            XCTAssertGreaterThanOrEqual(messages.count - start, 2)
            XCTAssertLessThan(messages.dropFirst(start).reduce(0) { $0 + $1.text.utf8.count }, 20_000)
        }
    }

    func testFirstSplitAndLastDismissalKeepOriginalEditorMountedOnEitherAxis() throws {
        try withWorkspace(count: 1) { workspace, canvas, _ in
            let layout = try XCTUnwrap(canvas.layout)
            let original = try XCTUnwrap(columns(layout).first)
            let host = try XCTUnwrap(original.view.superview)
            let editor = original.prompt
            let selection = NSRange(location: 1, length: 3)
            editor.setSelectedRange(selection)
            for side in [TabSplitSide.right, .bottom, .top, .left] {
                let before = layout.layoutRevision
                workspace.splitPane(original, side: side)
                XCTAssertTrue(canvas.layout === layout)
                XCTAssertEqual(layout.layoutRevision, before + 1)
                XCTAssertEqual(layout.splitView?.isVertical, side.vertical)
                XCTAssertTrue(original.view.superview === host)
                let new = try XCTUnwrap(columns(layout).first { $0 !== original })
                XCTAssertTrue(workspace.window?.firstResponder === new.prompt)
                workspace.closePane(new)
                XCTAssertTrue(canvas.layout === layout)
                XCTAssertEqual(layout.layoutRevision, before + 2)
                XCTAssertTrue(original.view.superview === host)
                XCTAssertTrue(workspace.window?.firstResponder === editor)
                XCTAssertEqual(editor.string, "Draft 0")
                XCTAssertEqual(editor.selectedRange(), selection)
                XCTAssertEqual(layout.snapshot, .pane(original.columnID))
                XCTAssertEqual(host.frame.size, canvas.viewport)
            }
        }
    }

    func testUnseenPaneKeepsItsDraftAcrossSaveCloseAndReopenWithoutBuildingViews() throws {
        try withWorkspace(count: 32) { workspace, canvas, store in
            let layout = try XCTUnwrap(canvas.layout)
            let panes = columns(layout)
            let last = try XCTUnwrap(panes.last)
            let session = try XCTUnwrap(last.session)
            XCTAssertFalse(last.isViewLoaded)
            XCTAssertEqual(last.draft, "Draft 31")
            XCTAssertTrue(last.transcriptDeferred)
            let drag = ChatTabDrag(sessionID: try XCTUnwrap(panes[0].session).id, columnID: panes[0].columnID)
            XCTAssertTrue(workspace.dropTab(drag, on: .right, in: panes[1]))
            store.flush()
            XCTAssertEqual(store.load()?.drafts[session.id], "Draft 31")
            XCTAssertFalse(last.isViewLoaded)
            workspace.closePane(last)
            XCTAssertFalse(last.isViewLoaded)
            XCTAssertNil(last.session)
            workspace.reopenClosedTab(nil)
            let reopened = try XCTUnwrap(columns(layout).first { $0.session === session })
            XCTAssertTrue(reopened.isMounted)
            XCTAssertFalse(reopened.transcriptDeferred)
            XCTAssertEqual(reopened.prompt.string, "Draft 31")
            XCTAssertTrue(workspace.window?.firstResponder === reopened.prompt)
        }
    }

    func testDistantChatsKeepDraftAndCatchUpOnKeyboardFocusWithoutDetachingBusyChat() throws {
        try withWorkspace(count: 24) { workspace, canvas, _ in
            let panes = columns(try XCTUnwrap(canvas.layout))
            let first = panes[0], busy = panes[1]
            let session = try XCTUnwrap(first.session)
            let busySession = try XCTUnwrap(busy.session)
            busySession.turn = "running"
            defer { busySession.turn = nil }
            session.report(.prose, "Initial reply")
            let selection = NSRange(location: 1, length: 3)
            first.prompt.setSelectedRange(selection)
            workspace.focusPreviousPane(nil)
            let deadline = Date().addingTimeInterval(2)
            while first.isMounted, Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            XCTAssertTrue(panes[23].isMounted)
            XCTAssertFalse(panes[23].transcriptDeferred)
            XCTAssertTrue(workspace.window?.firstResponder === panes[23].prompt)
            XCTAssertFalse(first.isMounted, "visible \(canvas.visibleRect), active \(first.isActivePane)")
            XCTAssertTrue(first.transcriptDeferred)
            XCTAssertTrue(busy.isMounted)
            XCTAssertFalse(busy.transcriptDeferred)
            session.report(.prose, "Reply while away")
            workspace.focusNextPane(nil)
            XCTAssertTrue(first.isMounted)
            XCTAssertFalse(first.transcriptDeferred)
            XCTAssertTrue(workspace.window?.firstResponder === first.prompt)
            XCTAssertEqual(first.prompt.string, "Draft 0")
            XCTAssertEqual(first.prompt.selectedRange(), selection)
            XCTAssertEqual(first.conversation.records.map(\.text), ["Initial reply", "Reply while away"])
        }
    }

    func testMovingResizingAndDismissingWhileBothChatsAreStreaming() throws {
        try withWorkspace(count: 6) { workspace, canvas, _ in
            let layout = try XCTUnwrap(canvas.layout)
            let panes = columns(layout)
            let left = try XCTUnwrap(panes[0].session)
            let right = try XCTUnwrap(panes[1].session)
            left.turn = "first"
            right.turn = "second"
            defer { left.turn = nil; right.turn = nil }
            for session in [left, right] { session.report(.prose, "Before", item: "reply", delta: true) }
            let drag = ChatTabDrag(sessionID: left.id, columnID: panes[0].columnID)
            XCTAssertTrue(workspace.dropTab(drag, on: .right, in: panes[1]))
            let split = try XCTUnwrap(layout.splitView)
            split.setPosition(layout.paneViews[0].frame.maxX + 16, ofDividerAt: 0)
            workspace.closePane(panes[1])
            XCTAssertEqual(right.turn, "second")
            XCTAssertFalse(columns(layout).contains { $0.session === right })
            for session in [left, right] { session.report(.prose, " during", item: "reply", delta: true) }
            workspace.reopenClosedTab(nil)
            let reopened = try XCTUnwrap(columns(layout).first { $0.session === right })
            XCTAssertTrue(workspace.window?.firstResponder === reopened.prompt)
            for (index, pane) in [panes[0], reopened].enumerated() {
                let session = try XCTUnwrap(pane.session)
                session.report(.prose, " after", item: "reply", delta: true)
                // Reading the snapshot flushes any batched deltas synchronously.
                XCTAssertEqual(pane.stream.recordsSnapshot().last?.text, "Before during after")
                XCTAssertEqual(pane.conversation.records.last?.text, "Before during after")
                XCTAssertEqual(session.history.last?.text, "Before during after")
                XCTAssertEqual(pane.draft, "Draft \(index)")
            }
        }
    }

    func testJumpToDistantChatDoesNotBuildTheChatsInBetween() throws {
        try withWorkspace(count: 48) { workspace, canvas, _ in
            let window = try XCTUnwrap(workspace.window)
            let panes = columns(try XCTUnwrap(canvas.layout))
            window.alphaValue = 0
            window.orderBack(nil)
            workspace.select(47, centerPane: true)
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            XCTAssertTrue(window.firstResponder === panes[47].prompt)
            XCTAssertFalse(panes[47].view.visibleRect.isEmpty)
            XCTAssertEqual(panes[47].draft, "Draft 47")
            XCTAssertTrue(panes[10..<38].allSatisfy { !$0.isViewLoaded },
                          "Loaded \(panes.filter(\.isViewLoaded).count) chats just to jump to the far end")
            workspace.focusNextPane(nil)
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            XCTAssertEqual(canvas.visibleRect.minX, 0, accuracy: 1)
            XCTAssertTrue(window.firstResponder === panes[0].prompt)
            XCTAssertFalse(panes[0].transcriptDeferred)
        }
    }

    func testAddingThenDismissingInWideCustomRowReturnsToOriginalWidths() throws {
        try withWorkspace(count: 9) { workspace, canvas, _ in
            let layout = try XCTUnwrap(canvas.layout)
            let split = try XCTUnwrap(layout.splitView)
            split.setPosition(layout.paneViews[0].frame.width + 160, ofDividerAt: 0)
            let before = layout.paneViews.map(\.frame)
            let width = canvas.canvasSize.width
            XCTAssertGreaterThan(before[0].width, before[1].width)
            let ids = Set(layout.snapshot.ids)
            for _ in 0..<4 {
                workspace.newChat(nil)
                let added = try XCTUnwrap(columns(layout).first { !ids.contains($0.columnID) })
                XCTAssertGreaterThan(canvas.canvasSize.width, width)
                workspace.closePane(added)
                XCTAssertEqual(canvas.canvasSize.width, width, accuracy: 1)
                XCTAssertEqual(layout.paneViews.map(\.frame), before)
                XCTAssertTrue(canvas.hasCustomSizing)
            }
        }
    }

    func testChangingDirectionOfTwoChatsInPlaceAndReturningToRow() throws {
        try withWorkspace(count: 2) { workspace, canvas, _ in
            let layout = try XCTUnwrap(canvas.layout)
            let panes = columns(layout)
            let drag = ChatTabDrag(sessionID: try XCTUnwrap(panes[0].session).id, columnID: panes[0].columnID)
            let split = try XCTUnwrap(layout.splitView)
            for side in [TabSplitSide.top, .bottom, .right, .left] {
                XCTAssertTrue(workspace.dropTab(drag, on: side, in: panes[1]))
                XCTAssertTrue(layout === canvas.layout)
                XCTAssertEqual(split.isVertical, side.vertical)
                let order = side.leading ? panes : Array(panes.reversed())
                XCTAssertEqual(layout.snapshot.ids, order.map(\.columnID))
                XCTAssertEqual(split.arrangedSubviews, order.compactMap { $0.view.superview })
                XCTAssertEqual(panes[0].draft, "Draft 0")
                let size = layout.paneViews[0].frame.size
                XCTAssertEqual(side.vertical ? size.width : size.height,
                               ((side.vertical ? split.bounds.width : split.bounds.height) - split.dividerThickness) / 2, accuracy: 1)
            }
        }
    }

    func testMovingIntoAndOutOfStackKeepsUnrelatedHostAndRestoresDraftSelection() throws {
        try withWorkspace(count: 6) { workspace, canvas, store in
            let layout = try XCTUnwrap(canvas.layout)
            let panes = columns(layout)
            let source = panes[0], target = panes[1]
            let unrelatedHost = try XCTUnwrap(panes[2].view.superview)
            let payload = ChatTabDrag(sessionID: try XCTUnwrap(source.session).id, columnID: source.columnID)
            let selection = NSRange(location: 1, length: 3)
            source.prompt.setSelectedRange(selection)
            for side in [TabSplitSide.bottom, .top, .right, .left] {
                XCTAssertTrue(workspace.dropTab(payload, on: side, in: target))
                XCTAssertTrue(canvas.layout === layout)
                XCTAssertTrue(panes[2].view.superview === unrelatedHost)
                XCTAssertTrue(workspace.window?.firstResponder === source.prompt)
                XCTAssertEqual(source.prompt.selectedRange(), selection)
                let order = columns(layout).map(\.columnID)
                XCTAssertEqual(order, layout.snapshot.ids)
                XCTAssertEqual(Set(order), Set(panes.map(\.columnID)))
                XCTAssertEqual(order.first, side.leading ? source.columnID : target.columnID)
                store.flush()
                let saved = try XCTUnwrap(store.load())
                XCTAssertEqual(saved.projects?[try XCTUnwrap(saved.selectedProject)]?.layout?.ids, order)
                XCTAssertEqual(saved.drafts[payload.sessionID], "Draft 0")
            }
        }
    }

    func testSuccessiveAddsAndDismissalsDoOneLayoutEachAndKeepSavedRowsShallow() throws {
        try withWorkspace(count: 6) { workspace, canvas, _ in
            let layout = try XCTUnwrap(canvas.layout)
            let original = columns(layout)
            let ids = Set(original.map(\.columnID))
            func depth(_ tree: PaneLayout) -> Int {
                guard case let .split(_, _, a, b) = tree else { return 0 }
                return 1 + max(depth(a), depth(b))
            }
            var added: [ChatColumn] = []
            for _ in 0..<12 {
                let revision = layout.layoutRevision
                workspace.newChat(nil)
                XCTAssertEqual(layout.layoutRevision, revision + 1)
                let created = try XCTUnwrap(columns(layout).first { !ids.contains($0.columnID) && !added.contains($0) })
                added.append(created)
                XCTAssertTrue(workspace.window?.firstResponder === created.prompt)
            }
            XCTAssertLessThanOrEqual(depth(layout.snapshot), 5)
            for pane in added.reversed() {
                let revision = layout.layoutRevision
                workspace.closePane(pane)
                XCTAssertEqual(layout.layoutRevision, revision + 1)
                XCTAssertNil(pane.session)
                XCTAssertNil(pane.view.superview)
            }
            XCTAssertTrue(layout === canvas.layout)
            XCTAssertEqual(layout.snapshot.ids, original.map(\.columnID))
        }
    }

    func testActivityReflowMatchesFreshTypesettingAndKeepsCollapsedOutputExpandable() throws {
        var renderer = NativeFeedRenderer(size: 14, analyses: [:])
        let output = (0..<80).map { "Entry \($0) in a long activity log, with several columns of text." }.joined(separator: "\n")
        let blocks = renderer.render(StreamRecord(kind: "You", text: "Keep these words wrapping correctly. 🏔️"))
            + renderer.render(StreamRecord(kind: "Agent", text: String(repeating: "A visible answer. ", count: 26)))
            + renderer.render(StreamRecord(kind: "Output", text: output))
        let row = NativeFeedRow(blocks: blocks, width: 350, images: [:], openHTML: { _ in }, openImage: { _ in })
        let stack = try XCTUnwrap(row.subviews.first as? NSStackView)
        let card = try XCTUnwrap(stack.arrangedSubviews.compactMap { $0 as? NativeCodeView }.last)
        XCTAssertTrue(card.isCollapsed)
        for width: CGFloat in [480, 780, 310, 505] {
            let fresh = blocks.reduce(CGFloat(20)) { $0 + NativeFeedLayout.height($1, width: width - 28, images: [:]) }
                + CGFloat(blocks.count - 1) * 8
            XCTAssertEqual(row.reflow(width: width, images: [:]), fresh, accuracy: 1)
            XCTAssertTrue(card.isCollapsed)
        }
        let preview = row.contentHeight
        card.setExpanded(true)
        XCTAssertGreaterThan(row.contentHeight, preview)
        XCTAssertEqual(card.source, output)
        card.setExpanded(false)
        XCTAssertEqual(row.contentHeight, preview)
    }

    func testResizingAtLatestKeepsFullHistoryAvailableForSelectAllAndNewReplies() throws {
        let panel = ConversationView(frame: NSRect(x: 0, y: 0, width: 480, height: 400))
        let window = NSWindow(contentRect: panel.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = panel
        defer { window.close() }
        panel.layoutSubtreeIfNeeded()
        let records = (0..<48).map { index in
            StreamRecord(kind: index.isMultiple(of: 2) ? "You" : "Agent",
                         text: "Message \(index). " + String(repeating: "Keep the whole conversation available. ", count: 22))
        }
        panel.replace(records)
        let full = panel.transcript.string
        panel.transcript.setSelectedRange(NSRange(location: 50, length: 20))
        panel.prepareForWidthChange()
        XCTAssertEqual(panel.firstRendered, 0)
        panel.transcript.setSelectedRange(NSRange(location: 0, length: 0))
        panel.prepareForWidthChange()
        window.setContentSize(NSSize(width: 560, height: 400))
        panel.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(panel.firstRendered, 0)
        XCTAssertEqual(panel.records, records)
        XCTAssertTrue(full.hasSuffix(panel.transcript.string))
        XCTAssertEqual(panel.scroll.documentVisibleRect.maxY, panel.transcript.bounds.maxY, accuracy: 1)
        let tail = panel.firstRendered
        let visible = panel.transcript.string
        let selection = NSRange(location: 30, length: 20)
        panel.transcript.setSelectedRange(selection)
        for scale: CGFloat in [0.86, 0.72, 1] {
            panel.textScale = scale
            panel.layoutSubtreeIfNeeded()
            XCTAssertEqual(panel.firstRendered, tail, "A density change must not bring back all the trimmed messages")
            XCTAssertEqual(panel.transcript.string.utf16.count, visible.utf16.count)
            XCTAssertEqual(panel.transcript.selectedRange(), selection)
        }
        panel.transcript.setSelectedRange(NSRange(location: 0, length: 0))
        panel.append(StreamRecord(kind: "Agent", text: "A new reply", itemID: "new"), merging: true)
        panel.transcript.selectAll(nil)
        XCTAssertEqual(panel.firstRendered, 0)
        XCTAssertTrue(panel.transcript.string.hasPrefix(full))
        XCTAssertTrue(panel.transcript.string.contains("A new reply"))
        XCTAssertEqual(panel.transcript.selectedRange().length, panel.transcript.string.utf16.count)
    }
}
