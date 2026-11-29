import AppKit
import XCTest
@testable import ThoughtStream

final class OpenInChatGPTUITests: XCTestCase {
    @MainActor
    private func columns(_ controller: NSViewController) -> [ChatColumn] {
        (controller as? ChatColumn).map { [$0] } ?? controller.children.flatMap(columns)
    }

    @MainActor
    func testPaneMenuDisablesDraftsOtherProvidersAndPendingForks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let pane = ChatColumn()
        pane.loadViewIfNeeded()
        var opened = 0
        pane.onOpenInChatGPT = { opened += 1 }
        let draft = Session(project: root, storageRoot: root)
        let pendingFork = Session(project: root, storageRoot: root, forkSource: "parent-thread")
        let otherProvider = Session(project: root, thread: "claude-session", storageRoot: root, provider: .claude)
        let codex = Session(project: root, thread: "real-codex-thread", storageRoot: root)
        defer { [draft, pendingFork, otherProvider, codex].forEach { $0.stop() } }
        for session in [draft, pendingFork, otherProvider] {
            pane.session = session
            let item = try XCTUnwrap(pane.makePaneMenu().item(withTitle: "Open in ChatGPT"))
            XCTAssertFalse(item.isEnabled)
            _ = NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item)
        }
        XCTAssertEqual(opened, 0, "The action must recheck eligibility even when invoked directly")
        pane.session = codex
        let item = try XCTUnwrap(pane.makePaneMenu().item(withTitle: "Open in ChatGPT"))
        XCTAssertTrue(item.isEnabled)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        XCTAssertEqual(opened, 1)
    }

    @MainActor
    func testFileActionUsesFocusedPaneAndMoreMenuUsesItsOwnPane() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = Session(project: root, title: "First", thread: "first-thread", storageRoot: root)
        let second = Session(project: root, title: "Second", thread: "second-thread", storageRoot: root)
        let firstRegion = UUID(), secondRegion = UUID()
        let state = WorkspaceStateStore(url: root.appendingPathComponent("workspace.json"))
        let layout = PaneLayout.split(vertical: true, fraction: 0.5, first: .pane(firstRegion), second: .pane(secondRegion))
        state.save(WorkspaceSnapshot(selectedProject: root.path, projects: [root.path: ProjectViewState(
            regions: [ChatRegionState(id: firstRegion, session: first.id), ChatRegionState(id: secondRegion, session: second.id)],
            layout: layout, focusedPane: secondRegion)]))
        state.flush()
        let workspace = WorkspaceWindow(restoredSessions: [first, second], stateStore: state)
        let window = try XCTUnwrap(workspace.window)
        defer { workspace.stopAll(); window.close(); try? FileManager.default.removeItem(at: root) }
        let panes = columns(try XCTUnwrap(window.contentViewController))
        let firstPane = try XCTUnwrap(panes.first { $0.session === first })
        let secondPane = try XCTUnwrap(panes.first { $0.session === second })
        var urls: [URL] = []
        workspace.chatGPTOpener = { urls.append($0); return true }
        window.makeFirstResponder(secondPane.prompt)

        let oldMenu = NSApp.mainMenu, oldWindows = NSApp.windowsMenu, oldHelp = NSApp.helpMenu, oldServices = NSApp.servicesMenu
        defer { NSApp.mainMenu = oldMenu; NSApp.windowsMenu = oldWindows; NSApp.helpMenu = oldHelp; NSApp.servicesMenu = oldServices }
        AppDelegate().installMenu(for: workspace)
        let file = try XCTUnwrap(NSApp.mainMenu?.items.compactMap(\.submenu).first { $0.title == "File" })
        let fileAction = try XCTUnwrap(file.item(withTitle: "Open in ChatGPT"))
        XCTAssertTrue(workspace.validateMenuItem(fileAction))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(fileAction.action), to: fileAction.target, from: fileAction))
        let paneAction = try XCTUnwrap(firstPane.makePaneMenu().item(withTitle: "Open in ChatGPT"))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(paneAction.action), to: paneAction.target, from: paneAction))
        XCTAssertEqual(urls.map(\.absoluteString), ["codex://threads/second-thread", "codex://threads/first-thread"])
        XCTAssertEqual(first.thread, "first-thread")
        XCTAssertEqual(second.thread, "second-thread")
        XCTAssertFalse(urls.contains { $0.absoluteString.contains(first.id.uuidString) || $0.absoluteString.contains(second.id.uuidString) })
        XCTAssertTrue(window.firstResponder === secondPane.prompt)

        second.thread = nil
        XCTAssertFalse(workspace.validateMenuItem(fileAction))
        workspace.openInChatGPT(nil)
        XCTAssertEqual(urls.count, 2)
    }

    @MainActor
    func testFailedOpenPresentsHelpfulAlertWithoutMutatingSession() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let session = Session(project: root, thread: "existing-thread", storageRoot: root)
        let workspace = WorkspaceWindow(restoredSessions: [session], stateStore: WorkspaceStateStore(url: root.appendingPathComponent("workspace.json")))
        defer { workspace.stopAll(); workspace.window?.close(); try? FileManager.default.removeItem(at: root) }
        workspace.chatGPTOpener = { _ in false }
        var alert: NSAlert?
        workspace.chatGPTOpenFailurePresenter = { alert = $0 }
        workspace.openInChatGPT(nil)
        XCTAssertEqual(alert?.messageText, "Couldn’t open ChatGPT")
        XCTAssertTrue(alert?.informativeText.contains("ChatGPT desktop app") == true)
        XCTAssertEqual(session.thread, "existing-thread")
        XCTAssertNil(session.turn)
    }
}
