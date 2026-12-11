import AppKit
import XCTest
@testable import ThoughtStream

/// Moving between projects must not rebuild, re-read or re-typeset what it can keep.
final class ProjectSwitchingTests: XCTestCase {
    @MainActor
    private func columns(_ workspace: WorkspaceWindow) -> [ChatColumn] {
        func descend(_ controller: NSViewController) -> [ChatColumn] {
            if let column = controller as? ChatColumn { return [column] }
            return controller.children.flatMap(descend)
        }
        return workspace.window?.contentViewController.map(descend) ?? []
    }

    @MainActor
    func testReturningToAProjectKeepsItsPanesAndShowsWhatChangedMeanwhile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = Session(project: root.appendingPathComponent("First"), title: "First", storageRoot: root)
        first.report(.user, "Question"); first.report(.prose, "Answer")
        let second = Session(project: root.appendingPathComponent("Second"), title: "Second", storageRoot: root)
        second.report(.user, "Elsewhere")
        let workspace = WorkspaceWindow(restoredSessions: [first, second], stateStore: WorkspaceStateStore(url: root.appendingPathComponent("workspace.json")))
        defer { workspace.stopAll(); workspace.window?.close() }
        workspace.selectProject(first.project.path)
        let pane = try XCTUnwrap(columns(workspace).first)
        XCTAssertTrue(pane.session === first)
        XCTAssertFalse(pane.transcriptDeferred)
        XCTAssertTrue(pane.conversation.transcript.string.contains("Answer"))
        pane.prompt.string = "Half-written"

        workspace.selectProject(second.project.path)
        XCTAssertFalse(columns(workspace).contains { $0 === pane }, "Only the project on screen is in the window")
        XCTAssertTrue(first.canReleaseHistory, "A parked pane holds its chat no more than a closed one")
        first.report(.prose, "Added while away")

        workspace.selectProject(first.project.path)
        XCTAssertTrue(columns(workspace).first === pane, "The pane returns; it is not built again")
        XCTAssertFalse(pane.transcriptDeferred)
        XCTAssertEqual(pane.prompt.string, "Half-written")
        XCTAssertTrue(pane.stream.recordsSnapshot().contains { $0.text == "Added while away" })
        XCTAssertTrue(pane.conversation.transcript.string.contains("Added while away"))

        // Nothing changed this time: the pane is shown as it was left.
        workspace.selectProject(second.project.path)
        workspace.selectProject(first.project.path)
        XCTAssertTrue(columns(workspace).first === pane)
        XCTAssertEqual(pane.stream.recordsSnapshot().filter { $0.text == "Added while away" }.count, 1)
    }

    @MainActor
    func testClosedPaneStaysClosedAfterVisitingAnotherProject() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("First")
        let chats = (0..<2).map { Session(project: project, title: "Chat \($0)", storageRoot: root) }
        chats.forEach { $0.report(.user, "Hello") }
        let other = Session(project: root.appendingPathComponent("Second"), title: "Other", storageRoot: root)
        other.report(.user, "Elsewhere")
        let workspace = WorkspaceWindow(restoredSessions: chats + [other], stateStore: WorkspaceStateStore(url: root.appendingPathComponent("workspace.json")))
        defer { workspace.stopAll(); workspace.window?.close() }
        workspace.selectProject(project.path)
        let panes = columns(workspace)
        XCTAssertEqual(panes.count, 2)
        workspace.closePane(panes[1])
        workspace.selectProject(other.project.path)
        workspace.selectProject(project.path)
        XCTAssertEqual(columns(workspace).map { $0.session?.id }, [chats[0].id])
        XCTAssertTrue(columns(workspace).first === panes[0])
    }

    @MainActor
    func testOffscreenPanesStayOutOfTheWindowUntilRevealed() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let chats = (0..<12).map { Session(project: root, title: "Chat \($0)", storageRoot: root) }
        let regions = chats.map { ChatRegionState(id: UUID(), session: $0.id) }
        let store = WorkspaceStateStore(url: root.appendingPathComponent("workspace.json"))
        store.save(WorkspaceSnapshot(selectedProject: root.path, projects: [root.path: ProjectViewState(
            regions: regions, layout: .arranged(regions.map(\.id), as: .columns), focusedPane: regions[0].id)]))
        store.flush()
        let workspace = WorkspaceWindow(restoredSessions: chats, stateStore: store)
        defer { workspace.stopAll(); workspace.window?.close() }
        let panes = columns(workspace)
        XCTAssertEqual(panes.count, 12)
        let last = try XCTUnwrap(panes.last)
        XCTAssertTrue(panes[0].isMounted)
        XCTAssertFalse(last.isMounted, "A pane scrolled out of view is not laid out with the window")
        XCTAssertGreaterThan(last.view.frame.width, 0, "It still knows the size it will have")
        workspace.select(11)
        XCTAssertTrue(last.isMounted)
        XCTAssertTrue(last.view.window === workspace.window)
        XCTAssertFalse(last.view.visibleRect.isEmpty)
    }

    @MainActor
    func testVeryLongConversationTypesetsItsRecentPartFirst() async throws {
        let panel = ConversationView(frame: NSRect(x: 0, y: 0, width: 520, height: 400))
        let window = NSWindow(contentRect: panel.frame, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = panel
        defer { window.close() }
        panel.layoutSubtreeIfNeeded()
        let body = String(repeating: "A sentence of ordinary length that wraps. ", count: 30)
        let messages = (0..<300).map { StreamRecord(kind: $0 % 2 == 0 ? "You" : "Agent", text: "Message \($0). " + body) }
        panel.replace(messages)
        panel.layoutSubtreeIfNeeded()
        XCTAssertEqual(panel.records.count, 300, "Every message is still part of the conversation")
        let firstShown = panel.firstRendered
        XCTAssertGreaterThan(firstShown, 0)
        XCTAssertTrue(panel.transcript.string.contains("Message 299. "))
        XCTAssertFalse(panel.transcript.string.contains("Message 0. "))
        XCTAssertEqual(panel.scroll.documentVisibleRect.maxY, panel.transcript.bounds.maxY, accuracy: 1)

        func offset(_ needle: String) throws -> CGFloat {
            let range = (panel.transcript.string as NSString).range(of: needle)
            XCTAssertNotEqual(range.location, NSNotFound)
            let layout = try XCTUnwrap(panel.transcript.layoutManager), container = try XCTUnwrap(panel.transcript.textContainer)
            let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            return layout.boundingRect(forGlyphRange: glyphs, in: container).minY - panel.scroll.documentVisibleRect.minY
        }
        // Scrolling up to the first message shown brings in the ones before it,
        // without moving what the reader is looking at.
        panel.scroll.contentView.scroll(to: .zero)
        panel.scroll.reflectScrolledClipView(panel.scroll.contentView)
        let marker = "Message \(firstShown). "
        let before = try offset(marker)
        let deadline = Date().addingTimeInterval(10)
        while panel.firstRendered == firstShown, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertLessThan(panel.firstRendered, firstShown)
        XCTAssertTrue(panel.transcript.string.contains("Message \(firstShown - 1). "))
        XCTAssertEqual(try offset(marker), before, accuracy: 1)

        // New messages still arrive at the end.
        panel.append(StreamRecord(kind: "Agent", text: "The newest reply.", itemID: "newest"), merging: true)
        XCTAssertTrue(panel.transcript.string.contains("The newest reply."))
        XCTAssertEqual(panel.records.count, 301)

        // Select All means all of it.
        panel.transcript.selectAll(nil)
        XCTAssertEqual(panel.firstRendered, 0)
        XCTAssertTrue(panel.transcript.string.contains("Message 0. "))
        XCTAssertEqual(panel.transcript.selectedRange().length, panel.transcript.string.utf16.count)
    }

    @MainActor
    func testOrdinaryConversationIsTypesetWhole() throws {
        let panel = ConversationView(frame: NSRect(x: 0, y: 0, width: 520, height: 400))
        panel.replace((0..<80).map { StreamRecord(kind: "Agent", text: "Reply \($0). " + String(repeating: "wrapping text ", count: 40)) })
        XCTAssertEqual(panel.firstRendered, 0)
        XCTAssertTrue(panel.transcript.string.contains("Reply 0. "))
    }

    @MainActor
    func testBubbleWidthMatchesStringDrawing() throws {
        let samples = ["Ready.", "Accents and emoji still fit: café, Ångström, 👋🏽.", "## Heading\n\nshort", "- one\n- two is longer\n  - nested",
                       "`inline` and **bold** and [a link](https://example.com)", "```swift\nlet value = 1\n\tindented\n```", String(repeating: "word ", count: 300)]
        for size: CGFloat in [11, 15] {
            for text in samples {
                var renderer = NativeFeedRenderer(size: size, analyses: [:])
                let message = NSMutableAttributedString()
                for block in renderer.render(StreamRecord(kind: "Agent", text: text)) {
                    switch block {
                    case .text(let value), .prose(let value, _), .code(let value, _, _): message.append(value)
                    default: break
                    }
                }
                let drawn = message.boundingRect(with: NSSize(width: 10_000, height: CGFloat.greatestFiniteMagnitude),
                                                 options: [.usesLineFragmentOrigin, .usesFontLeading]).width
                // Past the widest bubble every width lays out the same.
                XCTAssertEqual(min(608, ceil(ConversationView.naturalWidth(of: message))), min(608, ceil(drawn)), accuracy: 1, text)
            }
        }
    }

    @MainActor
    func testProtocolOutcomesAreRecoveredOnceThenOnlyFromNewEvents() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func completed(_ id: String, _ text: String) -> Data {
            Data((#"{"method":"item/completed","params":{"item":{"id":""# + id + #"","type":"agentMessage","phase":"final_answer","text":""# + text + "\"}}}\n").utf8)
        }
        let writer = Session(project: root, title: "Chat", storageRoot: root)
        writer.importSearchHistory([StreamRecord(kind: "You", text: "Hi"), StreamRecord(kind: "Agent", text: "Draft", itemID: "a1")])
        writer.stop()
        let folder = root.appendingPathComponent(writer.id.uuidString), log = folder.appendingPathComponent("protocol.jsonl")
        try completed("a1", "Final answer").write(to: log)

        let first = Session(project: root, id: writer.id, title: "Chat", storageRoot: root, deferHistory: true)
        XCTAssertEqual(first.history.last?.text, "Final answer")
        XCTAssertEqual(first.history.last?.isFinalResponse, true)
        first.report(.user, "Again"); first.report(.prose, "Second draft", item: "a2")
        first.stop()
        let saved = try XCTUnwrap(ConversationStore.metadata(in: folder))
        let mark = ((try JSONSerialization.jsonObject(with: saved)) as? [String: Any])?["protocolRecoveredThrough"] as? NSNumber
        XCTAssertEqual(mark?.intValue, completed("a1", "Final answer").count, "The saved history holds everything logged so far")

        // Only what was logged after the mark is read again.
        var rewritten = completed("a1", "Tampered ans")
        rewritten.append(completed("a2", "Second final"))
        try rewritten.write(to: log)
        let second = Session(project: root, id: writer.id, title: "Chat", storageRoot: root, deferHistory: true)
        let prose = second.history.filter { $0.kind == "Agent" }
        XCTAssertEqual(prose.map(\.text), ["Final answer", "Second final"])
        XCTAssertEqual(prose.last?.isFinalResponse, true)
        second.stop()
    }

    @MainActor
    func testLongProtocolLogIsRecoveredWithoutHoldingUpTheChat() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = Session(project: root, title: "Chat", storageRoot: root)
        writer.importSearchHistory([StreamRecord(kind: "You", text: "Hi"), StreamRecord(kind: "Agent", text: "Draft", itemID: "a1")])
        writer.stop()
        let log = root.appendingPathComponent(writer.id.uuidString).appendingPathComponent("protocol.jsonl")
        let delta = Data((#"{"method":"item/agentMessage/delta","params":{"delta":"some streamed words ","itemId":"a1"}}"# + "\n").utf8)
        var contents = Data()
        while contents.count < 9 * 1024 * 1024 { contents.append(delta) }
        contents.append(Data((#"{"method":"item/completed","params":{"item":{"id":"a1","type":"agentMessage","phase":"final_answer","text":"Final answer"}}}"# + "\n").utf8))
        try contents.write(to: log)

        let chat = Session(project: root, id: writer.id, title: "Chat", storageRoot: root, deferHistory: true)
        let pane = StreamPane(); _ = pane.view
        chat.attach(pane)
        XCTAssertEqual(pane.recordsSnapshot().last?.text, "Draft", "The chat opens as it was saved")
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline, pane.recordsSnapshot().last?.text != "Final answer" {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertEqual(pane.recordsSnapshot().last?.text, "Final answer", "The pane is corrected when the log has been read")
        XCTAssertEqual(pane.recordsSnapshot().last?.isFinalResponse, true)
        chat.detach(pane); chat.stop()
    }

    @MainActor
    func testNamingChatsDoesNotCountAsReadingThem() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let chat = Session(project: root, title: "Chat", storageRoot: root)
        chat.report(.user, "Hello")
        let read = chat.lastHistoryAccess
        Thread.sleep(forTimeInterval: 0.02)
        XCTAssertEqual(chat.residentHistory.map(\.text), ["Hello"])
        XCTAssertEqual(chat.lastHistoryAccess, read, "Background work must not keep an idle chat warm")
        _ = chat.history
        XCTAssertGreaterThan(chat.lastHistoryAccess, read)
        chat.stop()
    }

    func testClaudeTranscriptStampChangesOnlyWhenTheFileDoes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = URL(fileURLWithPath: "/tmp/stamp-project"), id = UUID().uuidString
        let directory = ClaudeHistory.directory(project, root: root)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent(id + ".jsonl")
        try Data("{}\n".utf8).write(to: file)
        let first = try XCTUnwrap(ClaudeHistory.stamp(id, project: project, root: root))
        XCTAssertEqual(ClaudeHistory.stamp(id, project: project, root: root), first)
        try Data("{}\n{}\n".utf8).write(to: file)
        XCTAssertNotEqual(ClaudeHistory.stamp(id, project: project, root: root), first)
        XCTAssertNil(ClaudeHistory.stamp("not-a-session", project: project, root: root))
    }
}
