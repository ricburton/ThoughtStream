import AppKit
import XCTest
@testable import ThoughtStream

final class ConversationVisibilityTests: XCTestCase {
    @MainActor
    func testRestoredBlankPanesAreRemovedFromChatOrderAcrossProjects() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = WorkspaceStateStore(url: root.appendingPathComponent("workspace.json"))
        let project = root.appendingPathComponent("Current")
        let otherProject = root.appendingPathComponent("Other")
        let drafts = (0..<3).map { index in
            Session(project: index == 2 ? otherProject : project, storageRoot: root)
        }
        let existing = Session(project: project, title: "Existing conversation", storageRoot: root)
        existing.report(.user, "An earlier message")
        let sessions = drafts + [existing]
        let regions = sessions.filter { $0.project == project }.map { ChatRegionState(id: UUID(), session: $0.id) }
        let otherRegion = ChatRegionState(id: UUID(), session: drafts[2].id)
        store.save(WorkspaceSnapshot(drafts: [drafts[2].id: "Keep this unsent draft"],
            selectedProject: project.path, projects: [
                project.path: ProjectViewState(regions: regions, layout: PaneLayout.arranged(regions.map(\.id), as: .columns), focusedPane: regions[0].id),
                otherProject.path: ProjectViewState(regions: [otherRegion], layout: .pane(otherRegion.id), focusedPane: otherRegion.id)
            ], sidebarConversationOrder: sessions.map(\.id)))
        store.flush()
        let workspace = WorkspaceWindow(restoredSessions: sessions, stateStore: store)
        defer { workspace.stopAll(); workspace.window?.close(); try? FileManager.default.removeItem(at: root) }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let content = try XCTUnwrap(workspace.window?.contentView)
        let table = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTableView }.first { $0.accessibilityLabel() == "Chats" })
        func titles() -> [String] {
            (0..<table.numberOfRows).compactMap {
                (workspace.tableView(table, viewFor: nil, row: $0) as? SidebarConversationCell)?.textField?.stringValue
            }
        }
        XCTAssertEqual(titles(), ["Existing conversation"])
        XCTAssertEqual(table.selectedRow, -1, "An active empty pane does not select a conversation")
        workspace.selectProject(otherProject.path)
        XCTAssertEqual(titles(), ["Existing conversation"])
        drafts[2].report(.system, "Connected")
        drafts[2].onStatus?("Ready")
        XCTAssertEqual(titles(), ["Existing conversation"])
        // Starting a previously saved draft should prepend it, not revive its old draft rank.
        drafts[2].title = "Started conversation"
        drafts[2].report(.user, "Keep this unsent draft")
        drafts[2].onStatus?("Ready")
        XCTAssertEqual(titles(), ["Started conversation", "Existing conversation"])
        XCTAssertEqual(table.selectedRow, 0)
        workspace.stopAll()
        XCTAssertEqual(store.load()?.sidebarConversationOrder, [drafts[2].id, existing.id])
        XCTAssertEqual(store.load()?.drafts[drafts[2].id], "Keep this unsent draft")
    }

    @MainActor
    func testOnlyConversationActivityMakesDraftVisible() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let draft = Session(project: root, storageRoot: root)
        defer { draft.stop() }
        XCTAssertFalse(draft.hasStartedConversation)
        draft.ready = true
        draft.report(.system, "Connected")
        draft.report(.error, "Sign in before sending")
        XCTAssertFalse(draft.hasStartedConversation)
        // Image-only messages are also represented by a user record.
        draft.report(.user, "{\"type\":\"local_image\"}")
        XCTAssertTrue(draft.hasStartedConversation)
        draft.stop()
        let restored = Session(project: root, id: draft.id, storageRoot: root)
        defer { restored.stop() }
        XCTAssertTrue(restored.hasStartedConversation)

        for session in [
            Session(project: root, thread: "remote-history", storageRoot: root, needsHistory: true),
            Session(project: root, storageRoot: root, provider: .claude, forkSource: "source"),
            Session(project: root, storageRoot: root)
        ] {
            if session.thread == nil && session.forkSource == nil { session.turn = "running" }
            XCTAssertTrue(session.hasStartedConversation)
            session.stop()
        }
    }

    @MainActor
    func testDraftKeepsItsRegionButStaysOutOfChatsUntilConversationStarts() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = WorkspaceStateStore(url: root.appendingPathComponent("workspace.json"))
        let draft = Session(project: root, storageRoot: root)
        let image = ChatAttachment(id: UUID(), name: "Draft image", path: root.appendingPathComponent("draft.png").path)
        store.save(WorkspaceSnapshot(primary: draft.id, drafts: [draft.id: "Restored draft"], attachmentDrafts: [draft.id: [image]]))
        store.flush()
        let workspace = WorkspaceWindow(restoredSessions: [draft], stateStore: store)
        let window = try XCTUnwrap(workspace.window)
        var createdID: UUID?
        defer {
            workspace.stopAll(); window.close()
            if let createdID { try? FileManager.default.removeItem(at: Session.base.appendingPathComponent(createdID.uuidString)) }
            try? FileManager.default.removeItem(at: root)
        }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func columns(_ controller: NSViewController) -> [ChatColumn] {
            if let column = controller as? ChatColumn { return [column] }
            return controller.children.flatMap(columns)
        }
        let content = try XCTUnwrap(window.contentView)
        let live = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTableView }.first { $0.accessibilityLabel() == "Chats" })
        let projects = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTableView }.first { $0.accessibilityLabel() == "Projects" })
        let column = try XCTUnwrap(columns(try XCTUnwrap(window.contentViewController)).first)
        func titles() -> [String] {
            (0..<live.numberOfRows).compactMap { (workspace.tableView(live, viewFor: nil, row: $0) as? SidebarConversationCell)?.textField?.stringValue }
        }
        XCTAssertEqual(titles(), ["No chats yet"])
        XCTAssertFalse(workspace.tableView(live, shouldSelectRow: 0))
        XCTAssertEqual((workspace.tableView(projects, viewFor: nil, row: 0) as? SidebarProjectCell)?.toolTip, "\(root.path)\n0 chats")
        XCTAssertEqual(column.prompt.string, "Restored draft")
        XCTAssertEqual(column.attachments, [image])
        column.prompt.string = "Keep my draft"
        workspace.newChat(nil)
        let second = try XCTUnwrap(columns(try XCTUnwrap(window.contentViewController)).last?.session)
        createdID = second.id
        XCTAssertNotEqual(second.id, draft.id)
        XCTAssertEqual(titles(), ["No chats yet"])
        XCTAssertEqual(columns(try XCTUnwrap(window.contentViewController)).count, 2)
        workspace.select(0, in: column)
        XCTAssertTrue(column.session === draft)
        XCTAssertEqual(column.prompt.string, "Keep my draft")
        XCTAssertEqual(column.attachments, [image])
        XCTAssertTrue(column.sendButton.isEnabled)
        workspace.stopAll()
        XCTAssertEqual(store.load()?.drafts[draft.id], "Keep my draft")
        XCTAssertEqual(store.load()?.attachmentDrafts?[draft.id], [image])

        // Simulate the same user record and status notifications produced by sending.
        draft.title = "First conversation"
        draft.report(.user, "Keep my draft")
        draft.receive(["method": "turn/started", "params": ["turn": ["id": "first-turn"]]])
        XCTAssertEqual(titles(), ["First conversation"])
        XCTAssertEqual(live.selectedRow, 0)
        second.title = "Second conversation"
        second.report(.user, "A newer message")
        second.onStatus?("Ready")
        // New chats enter at the top; finishing a turn preserves that saved order.
        XCTAssertEqual(titles(), ["Second conversation", "First conversation"])
        draft.receive(["method": "turn/completed", "params": ["turn": ["id": "first-turn", "status": "completed"]]])
        XCTAssertEqual(titles(), ["Second conversation", "First conversation"])
        XCTAssertEqual(live.selectedRow, 1)
    }

    @MainActor
    func testRestoredSessionsHideSystemTemporaryAndEphemeralScratchProjects() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("restore-visibility-" + UUID().uuidString)
        let sessionsRoot = root.appendingPathComponent("Sessions", isDirectory: true)
        let existingTempProject = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let existingTmpEmpty = URL(fileURLWithPath: "/tmp/thoughtstream-empty-" + UUID().uuidString, isDirectory: true)
        let existingTmpStarted = URL(fileURLWithPath: "/tmp/thoughtstream-live-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: sessionsRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: existingTempProject, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: existingTmpEmpty, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: existingTmpStarted, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: existingTmpEmpty)
            try? FileManager.default.removeItem(at: existingTmpStarted)
        }

        let realProject = Session(project: URL(fileURLWithPath: "/Users/example/Projects/HomeCam"), title: "Real chat", thread: "real-1", storageRoot: sessionsRoot)
        let movedRealProject = Session(project: URL(fileURLWithPath: "/Users/example/Projects/ArchivedApp"), title: "Moved chat", thread: "real-2", storageRoot: sessionsRoot)
        let varFoldersEmpty = Session(project: URL(fileURLWithPath: "/var/folders/v_/4_6f4d8s2fd4spqp242f476r0000gn/T/\(UUID().uuidString)"), title: "New chat", storageRoot: sessionsRoot)
        let systemTempStarted = Session(project: existingTempProject, title: "Recovered chat", thread: "new", storageRoot: sessionsRoot, needsHistory: true)
        let deletedTmp = Session(project: URL(fileURLWithPath: "/private/tmp/thoughtstream-deleted-\(UUID().uuidString)"), title: "Deleted preview", thread: "tmp-dead", storageRoot: sessionsRoot)
        let liveTmpEmpty = Session(project: existingTmpEmpty, title: "New chat", storageRoot: sessionsRoot)
        let liveTmpStarted = Session(project: existingTmpStarted, title: "Live scratch", thread: "tmp-live", storageRoot: sessionsRoot)

        let created = [realProject, movedRealProject, varFoldersEmpty, systemTempStarted, deletedTmp, liveTmpEmpty, liveTmpStarted]
        for session in created { session.stop() }

        let restored = Session.restored(from: sessionsRoot)
        defer { for session in restored { session.stop() } }
        let restoredIDs = Set(restored.map(\.id))

        XCTAssertTrue(restoredIDs.contains(realProject.id))
        XCTAssertTrue(restoredIDs.contains(movedRealProject.id))
        XCTAssertTrue(restoredIDs.contains(liveTmpStarted.id))
        XCTAssertFalse(restoredIDs.contains(varFoldersEmpty.id))
        XCTAssertFalse(restoredIDs.contains(systemTempStarted.id))
        XCTAssertFalse(restoredIDs.contains(deletedTmp.id))
        XCTAssertFalse(restoredIDs.contains(liveTmpEmpty.id))
    }

    @MainActor
    func testStartupPrefersStartedProjectAndIsolatesNewSessionStorage() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = WorkspaceStateStore(url: root.appendingPathComponent("workspace.json"))
        let emptyProject = root.appendingPathComponent("EmptyUUID", isDirectory: true)
        let activeProject = root.appendingPathComponent("HomeCam", isDirectory: true)
        let draft = Session(project: emptyProject, storageRoot: root)
        let started = Session(project: activeProject, title: "Camera check", storageRoot: root)
        started.report(.user, "Check the front door feed")

        // Place the unstarted draft first to ensure startup still prefers the started project.
        let workspace = WorkspaceWindow(restoredSessions: [draft, started], stateStore: store)
        defer { workspace.stopAll(); workspace.window?.close(); try? FileManager.default.removeItem(at: root) }

        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func columns(_ controller: NSViewController) -> [ChatColumn] {
            if let column = controller as? ChatColumn { return [column] }
            return controller.children.flatMap(columns)
        }
        let content = try XCTUnwrap(workspace.window?.contentView)
        let projects = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTableView }.first { $0.accessibilityLabel() == "Projects" })
        let projectNames = (0..<projects.numberOfRows).compactMap {
            (workspace.tableView(projects, viewFor: nil, row: $0) as? SidebarProjectCell)?.textField?.stringValue
        }
        XCTAssertEqual(projectNames, ["HomeCam"])

        workspace.newChat(nil)
        workspace.splitStream(nil)
        let created = columns(try XCTUnwrap(workspace.window?.contentViewController)).compactMap(\.session).filter { $0.id != started.id }
        XCTAssertFalse(created.isEmpty)
        for session in created {
            XCTAssertEqual(session.storageRoot.standardizedFileURL, root.standardizedFileURL)
            XCTAssertFalse(FileManager.default.fileExists(atPath: Session.base.appendingPathComponent(session.id.uuidString).path))
        }
    }
}
