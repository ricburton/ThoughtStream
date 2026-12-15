import AppKit
import XCTest
@testable import ThoughtStream

@MainActor
final class APIKeySettingsTests: XCTestCase {
    func testAllProviderControlsSubmitAndClearSecureEntry() async throws {
        var submissions: [(AccountProvider, String?)] = []
        let controls = ProviderAccountControls.all { provider, key, _ in
            submissions.append((provider, key))
            return "Fixture connection accepted"
        }
        XCTAssertEqual(controls.count, AccountProvider.allCases.count)
        for control in controls {
            control.keyField.stringValue = "synthetic-\(control.provider.title)"
            control.connectKey.performClick(nil)
            XCTAssertEqual(control.keyField.stringValue, "", "Clear the secret as soon as connection starts")
            for _ in 0..<20 where !control.connectKey.isEnabled { await Task.yield() }
            XCTAssertEqual(control.status.stringValue, "Fixture connection accepted")
            XCTAssertEqual(submissions.last?.0, control.provider)
            XCTAssertEqual(submissions.last?.1, "synthetic-\(control.provider.title)")
        }
    }

    func testServerSheetUsesSecureFieldAndRegistryCredentialStorage() async throws {
        let suite = "APIKeySettingsTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let credentials = LocalEndpointCredentials()
        let registry = LocalModelRegistry(defaults: defaults, credentials: credentials, discover: { [] })
        let controls = ProviderAccountControls.all { _, _, _ in "Fixture" }
        let settings = SettingsWindowController(target: NSObject(), actions: [:], accounts: controls, localModels: registry)
        let panel = try XCTUnwrap(settings.window)
        defer { panel.close() }
        let content = try XCTUnwrap(panel.contentView)
        let navigation = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTableView }.first)
        navigation.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        settings.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification, object: navigation))
        content.layoutSubtreeIfNeeded()
        XCTAssertEqual(descendants(content).compactMap { $0 as? NSSecureTextField }.count, AccountProvider.allCases.count)
        try capture(content, path: "/tmp/thoughtstream-api-accounts.png")

        navigation.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
        settings.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification, object: navigation))
        settings.showWindow(nil)
        let add = try XCTUnwrap(descendants(content).compactMap { $0 as? NSButton }.first { $0.title == "Add Server…" })
        add.performClick(nil)
        let sheet = try XCTUnwrap(panel.attachedSheet)
        let fields = descendants(try XCTUnwrap(sheet.contentView)).compactMap { $0 as? NSTextField }
        let address = try XCTUnwrap(fields.first { $0.accessibilityLabel() == "Server address" })
        let key = try XCTUnwrap(fields.first { $0.accessibilityLabel() == "Server API key (optional)" } as? NSSecureTextField)
        address.stringValue = "https://models.example.test/v1"
        key.stringValue = "synthetic-ui-key"
        panel.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        let runtime = try XCTUnwrap(LocalRuntime.custom(address.stringValue))
        for _ in 0..<50 where credentials.key(for: runtime) == nil { await Task.yield() }
        XCTAssertEqual(credentials.key(for: runtime), "synthetic-ui-key")
        XCTAssertEqual(key.stringValue, "")
        XCTAssertEqual(defaults.stringArray(forKey: LocalRuntime.customEndpointsKey), [runtime.baseURL.absoluteString])
        let saved = try JSONSerialization.data(withJSONObject: defaults.persistentDomain(forName: suite) ?? [:])
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("synthetic-ui-key"))
    }

    func testSettingsRepeatsScanWhenCredentialsChangeDuringDiscovery() async throws {
        let suite = "APIKeySettingsTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let gate = SettingsScanGate()
        let runtime = try XCTUnwrap(LocalRuntime.custom("https://models.example.test"))
        let fresh = LocalRuntimeStatus(runtime: runtime, isRunning: true,
                                       models: [LocalModel(runtime: runtime, name: "fresh-model")], isInstalled: false)
        let registry = LocalModelRegistry(defaults: defaults, credentials: LocalEndpointCredentials(),
                                          discover: { await gate.discover(fresh: fresh) })
        let settings = SettingsWindowController(target: NSObject(), actions: [:], accounts: [], localModels: registry)
        let panel = try XCTUnwrap(settings.window)
        defer { panel.close() }
        let content = try XCTUnwrap(panel.contentView)
        let navigation = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTableView }.first)
        navigation.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
        settings.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification, object: navigation))
        let rescan = try XCTUnwrap(descendants(content).compactMap { $0 as? NSButton }.first { $0.title == "Look Again" })
        rescan.performClick(nil)
        for _ in 0..<100 {
            if await gate.calls > 0 { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        let started = await gate.calls
        XCTAssertEqual(started, 1)
        try registry.setAPIKey("synthetic-new-key", for: runtime)
        rescan.performClick(nil)
        await gate.release()
        for _ in 0..<100 where registry.models.isEmpty { try await Task.sleep(nanoseconds: 1_000_000) }
        let calls = await gate.calls
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(registry.models.map(\.name), ["fresh-model"])
    }

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    private func capture(_ view: NSView, path: String) throws {
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
    }
}

private actor SettingsScanGate {
    private(set) var calls = 0
    private var waiting: CheckedContinuation<Void, Never>?

    func discover(fresh: LocalRuntimeStatus) async -> [LocalRuntimeStatus] {
        calls += 1
        if calls == 1 {
            await withCheckedContinuation { waiting = $0 }
            return []
        }
        return [fresh]
    }

    func release() { waiting?.resume(); waiting = nil }
}
