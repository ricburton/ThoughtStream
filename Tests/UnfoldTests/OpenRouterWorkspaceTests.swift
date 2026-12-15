import AppKit
import XCTest
@testable import ThoughtStream

@MainActor
final class OpenRouterWorkspaceTests: XCTestCase {
    func testSearchSelectionUpdatesOnlyItsChatAndSurvivesCatalogRefresh() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let saved = UserDefaults.standard.string(forKey: "thoughtstream.openrouter.model")
        defer { UserDefaults.standard.set(saved, forKey: "thoughtstream.openrouter.model") }
        let first = Session(project: root, storageRoot: root, provider: .openrouter)
        let second = Session(project: root, storageRoot: root, provider: .openrouter)
        first.setInferenceSettings(.init(model: "", effort: "default", tier: "default"))
        second.setInferenceSettings(.init(model: "vendor/keep", effort: "default", tier: "default"))
        let store = WorkspaceStateStore(url: root.appendingPathComponent("workspace.json"))
        store.save(WorkspaceSnapshot(selectedProject: root.path, projects: [root.path:
            ProjectViewState(primary: first.id, primaryTabs: [first.id, second.id])]))
        store.flush()
        let workspace = WorkspaceWindow(restoredSessions: [first, second], stateStore: store)
        defer { workspace.stopAll(); workspace.window?.close() }
        let window = try XCTUnwrap(workspace.window)
        let model = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSPopUpButton }
            .first { $0.accessibilityLabel() == "Model" })
        workspace.applyModelList([["model": "vendor/first", "displayName": "First Model"]])
        XCTAssertEqual(workspace.chosenSettings.model, "")
        let search = try XCTUnwrap(model.itemArray.first { $0.title == "Search OpenRouter Models…" })
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(search.action), to: search.target, from: search))
        let sheet = try XCTUnwrap(window.attachedSheet)
        let views = descendants(try XCTUnwrap(sheet.contentView))
        let field = try XCTUnwrap(views.compactMap { $0 as? NSSearchField }.first)
        field.stringValue = "second"
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        workspace.applyModelList([
            ["model": "vendor/first", "displayName": "First Model"],
            ["model": "vendor/second:free", "displayName": "Second Model"]
        ])
        let table = try XCTUnwrap(views.compactMap { $0 as? NSTableView }.first)
        XCTAssertEqual(field.stringValue, "second")
        XCTAssertEqual(table.numberOfRows, 1, "The open search receives newly fetched models")
        let choose = try XCTUnwrap(views.compactMap { $0 as? NSButton }.first { $0.title == "Use Model" })
        choose.performClick(nil)
        XCTAssertEqual(first.inferenceSettings.model, "vendor/second:free")
        XCTAssertEqual(workspace.chosenSettings.model, "vendor/second:free")
        XCTAssertEqual(second.inferenceSettings.model, "vendor/keep")
        workspace.applyModelList([["model": "vendor/newer", "displayName": "Newer Model"]])
        XCTAssertEqual(workspace.chosenSettings.model, "vendor/second:free", "Unavailable selections remain explicit")
    }

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
}
