import AppKit
import XCTest
@testable import ThoughtStream

final class ProjectRemovalTests: XCTestCase {
    @MainActor
    private func titles<Cell: NSTableCellView>(_ workspace: WorkspaceWindow, _ table: NSTableView, _ type: Cell.Type) -> [String] {
        (0..<table.numberOfRows).compactMap {
            (workspace.tableView(table, viewFor: nil, row: $0) as? Cell)?.textField?.stringValue
        }
    }

    @MainActor
    private func chatsTable(_ workspace: WorkspaceWindow) throws -> NSTableView {
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let content = try XCTUnwrap(workspace.window?.contentView)
        return try XCTUnwrap(descendants(content).compactMap { $0 as? NSTableView }.first { $0.accessibilityLabel() == "Chats" })
    }

    @MainActor
    private func chat(_ name: String, in root: URL, time: TimeInterval) -> Session {
        let session = Session(project: root.appendingPathComponent(name), title: "\(name) chat", storageRoot: root)
        session.importSearchHistory([StreamRecord(kind: "You", text: name, time: Date(timeIntervalSince1970: time))])
        return session
    }

    @MainActor
    func testRemovingHidesTheProjectAndItsChatsUntilItIsOpenedAgain() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = WorkspaceStateStore(url: root.appendingPathComponent("workspace.json"))
        let alpha = chat("Alpha", in: root, time: 300), beta = chat("Beta", in: root, time: 200), gamma = chat("Gamma", in: root, time: 100)
        let workspace = WorkspaceWindow(restoredSessions: [alpha, beta, gamma], stateStore: store)
        defer { workspace.stopAll(); workspace.window?.close(); try? FileManager.default.removeItem(at: root) }
        let projects = workspace.projectHistoryTable
        let chats = try chatsTable(workspace)
        workspace.selectProject(beta.project.path)
        XCTAssertEqual(titles(workspace, projects, SidebarProjectCell.self), ["Alpha", "Beta", "Gamma"])

        // Another project goes without disturbing the open one.
        workspace.removeProject(gamma.project.path)
        XCTAssertEqual(titles(workspace, projects, SidebarProjectCell.self), ["Alpha", "Beta"])
        XCTAssertFalse(titles(workspace, chats, SidebarConversationCell.self).contains("Gamma chat"))
        XCTAssertEqual(workspace.window?.title, "Beta chat")

        // Removing the open project moves to its neighbour.
        workspace.removeProject(beta.project.path)
        XCTAssertEqual(titles(workspace, projects, SidebarProjectCell.self), ["Alpha"])
        XCTAssertEqual(titles(workspace, chats, SidebarConversationCell.self), ["Alpha chat"])
        XCTAssertEqual(workspace.window?.title, "Alpha chat")
        workspace.stopAll()
        XCTAssertEqual(store.load()?.removedProjects.map(Set.init), [beta.project.path, gamma.project.path])
        XCTAssertFalse(beta.history.isEmpty, "Removing a project deletes nothing")

        let restored = WorkspaceWindow(restoredSessions: [alpha, beta, gamma], stateStore: store)
        defer { restored.stopAll(); restored.window?.close() }
        let restoredProjects = restored.projectHistoryTable
        XCTAssertEqual(titles(restored, restoredProjects, SidebarProjectCell.self), ["Alpha"])
        XCTAssertEqual(titles(restored, try chatsTable(restored), SidebarConversationCell.self), ["Alpha chat"])
        // Opening the folder again brings the project and its chats back.
        restored.selectProject(beta.project.path)
        XCTAssertEqual(titles(restored, restoredProjects, SidebarProjectCell.self), ["Alpha", "Beta"])
        XCTAssertEqual(titles(restored, try chatsTable(restored), SidebarConversationCell.self), ["Alpha chat", "Beta chat"])
        XCTAssertEqual(restored.window?.title, "Beta chat")
    }

    @MainActor
    func testRemovingTheLastProjectReturnsToTheWelcomePane() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = WorkspaceStateStore(url: root.appendingPathComponent("workspace.json"))
        let only = chat("Only", in: root, time: 100)
        let workspace = WorkspaceWindow(restoredSessions: [only], stateStore: store)
        defer { workspace.stopAll(); workspace.window?.close(); try? FileManager.default.removeItem(at: root) }
        let remove = NSMenuItem(title: "Remove Project", action: #selector(WorkspaceWindow.removeCurrentProject(_:)), keyEquivalent: "")
        XCTAssertTrue(workspace.validateMenuItem(remove))
        workspace.removeCurrentProject(nil)
        XCTAssertEqual(workspace.projectHistoryTable.numberOfRows, 0)
        XCTAssertEqual(workspace.window?.title, "ThoughtStream")
        XCTAssertFalse(workspace.validateMenuItem(remove))
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let content = try XCTUnwrap(workspace.window?.contentView)
        XCTAssertTrue(descendants(content).contains { $0.nextResponder is WelcomePane })
        // A chat reached again, here by reopening it, restores its project.
        workspace.select(0)
        XCTAssertEqual(titles(workspace, workspace.projectHistoryTable, SidebarProjectCell.self), ["Only"])
        XCTAssertEqual(workspace.window?.title, "Only chat")
    }

    @MainActor
    func testProjectRowsOfferRemovalFromTheirContextMenu() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = WorkspaceStateStore(url: root.appendingPathComponent("workspace.json"))
        let alpha = chat("Alpha", in: root, time: 300), beta = chat("Beta", in: root, time: 200)
        let workspace = WorkspaceWindow(restoredSessions: [alpha, beta], stateStore: store)
        defer { workspace.stopAll(); workspace.window?.close(); try? FileManager.default.removeItem(at: root) }
        let table = workspace.projectHistoryTable
        let menu = try XCTUnwrap(table.menu)
        workspace.toggleProjectHistory(alpha.project.path)
        XCTAssertEqual(titles(workspace, table, NSTableCellView.self), ["Alpha", "Alpha chat", "Beta"])
        // Chat rows have no menu.
        table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        workspace.menuNeedsUpdate(menu)
        XCTAssertTrue(menu.items.isEmpty)
        table.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
        workspace.menuNeedsUpdate(menu)
        XCTAssertEqual(menu.items.map(\.title), ["Remove Project"])
        let item = try XCTUnwrap(menu.items.first)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        XCTAssertEqual(titles(workspace, table, NSTableCellView.self), ["Alpha", "Alpha chat"])
    }
}
