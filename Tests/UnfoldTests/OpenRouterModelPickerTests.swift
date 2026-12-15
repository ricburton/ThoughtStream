import AppKit
import XCTest
@testable import ThoughtStream

final class OpenRouterModelPickerTests: XCTestCase {
    @MainActor
    func testCatalogRefreshPreservesAnOpenSearchAndHighlightedModel() {
        _ = NSApplication.shared
        let owner = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 900, height: 650),
                             styleMask: [.titled], backing: .buffered, defer: false)
        owner.isReleasedWhenClosed = false
        let picker = OpenRouterModelPicker()
        defer { picker.dismiss(); owner.close() }
        var selections: [String] = []
        picker.show(in: owner, records: [], selected: "", isLoading: true) { selections.append($0) }
        picker.field.stringValue = "vendor-b"
        picker.updateResults()
        let records: [[String: Any]] = [
            ["model": "vendor-a/first", "displayName": "First Model"],
            ["model": "vendor-b/second", "displayName": "Second Model"],
            ["model": "vendor-b/third", "displayName": "Third Model"]
        ]
        picker.update(records: records, selected: "")
        XCTAssertEqual(picker.field.stringValue, "vendor-b")
        XCTAssertEqual(picker.results.map(\.id), ["vendor-b/second", "vendor-b/third"])
        picker.moveSelection(by: 1)
        picker.update(records: records + [["model": "vendor-b/new", "displayName": "New Model"]], selected: "")
        XCTAssertEqual(picker.results[picker.table.selectedRow].id, "vendor-b/third")
        picker.activateSelection()
        XCTAssertEqual(selections, ["vendor-b/third"])
    }

    @MainActor
    func testFullCatalogIsSearchableAndPreservesProviderQualifiedIDs() {
        var records: [[String: Any]] = (0..<700).map {
            ["model": "provider/model-\($0)", "displayName": "Model \($0)"]
        }
        records += [
            ["model": "vendor-a/shared:free", "displayName": "Café Reasoner"],
            ["id": "vendor-b/shared:free", "name": "Café Reasoner"],
            ["model": "vendor-a/shared:free", "displayName": "Duplicate"],
            ["displayName": "No identifier"]
        ]
        let items = OpenRouterModelPicker.catalogItems(records)
        XCTAssertEqual(items.count, 702)
        XCTAssertEqual(items.filter { $0.matches("vendor-b cafe :free") }.map(\.id), ["vendor-b/shared:free"])
        XCTAssertEqual(items.filter { $0.matches("provider/model-699") }.map(\.id), ["provider/model-699"])
        XCTAssertEqual(items.filter { $0.matches("CAFÉ reasoner") }.count, 2)
        XCTAssertEqual(items.filter { $0.matches("does-not-exist") }.count, 0)
    }

    @MainActor
    func testSearchSelectionAndCancelPreserveTheOwnersDraft() throws {
        _ = NSApplication.shared
        let owner = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 900, height: 650),
                             styleMask: [.titled], backing: .buffered, defer: false)
        owner.isReleasedWhenClosed = false
        let composer = NSTextField(frame: NSRect(x: 20, y: 20, width: 400, height: 40))
        composer.stringValue = "Keep this draft"
        owner.contentView?.addSubview(composer)
        owner.makeFirstResponder(composer)
        let picker = OpenRouterModelPicker()
        defer { picker.dismiss(); owner.close() }
        var selections: [String] = []
        let records: [[String: Any]] = [
            ["model": "vendor-a/model", "displayName": "Same display name"],
            ["model": "vendor-b/model", "displayName": "Same display name"]
        ]
        picker.show(in: owner, records: records, selected: "vendor-b/model") { selections.append($0) }
        XCTAssertTrue(picker.isVisible)
        XCTAssertTrue(picker.panel.sheetParent === owner)
        XCTAssertEqual(picker.results[picker.table.selectedRow].id, "vendor-b/model")
        if let path = ProcessInfo.processInfo.environment["THOUGHTSTREAM_OPENROUTER_PREVIEW"], let view = picker.panel.contentView {
            view.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
        }
        picker.field.stringValue = "vendor-a"
        picker.updateResults()
        XCTAssertEqual(picker.results.map(\.id), ["vendor-a/model"])
        picker.activateSelection()
        XCTAssertEqual(selections, ["vendor-a/model"])
        XCTAssertFalse(picker.isVisible)
        XCTAssertEqual(composer.stringValue, "Keep this draft")
        picker.show(in: owner, records: records, selected: "vendor-a/model") { selections.append($0) }
        picker.field.stringValue = "no such model"
        picker.updateResults()
        picker.activateSelection()
        XCTAssertTrue(picker.isVisible)
        picker.dismiss()
        XCTAssertEqual(selections, ["vendor-a/model"])
    }
}
