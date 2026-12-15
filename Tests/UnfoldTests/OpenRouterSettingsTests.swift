import AppKit
import XCTest
@testable import ThoughtStream

@MainActor
final class OpenRouterSettingsTests: XCTestCase {
    func testBrowserSignInCanBeCancelledWithoutChangingTheAccount() async throws {
        let previous = OpenRouterConnection.sessionAPIKey
        defer { OpenRouterConnection.sessionAPIKey = previous }
        OpenRouterConnection.sessionAPIKey = "existing-fixture"
        let controls = ProviderAccountControls.all(authorize: { _, status in
            status("Waiting for browser approval…")
            try await Task.sleep(nanoseconds: 60_000_000_000)
            XCTFail("Cancellation must interrupt browser authorization")
            return "Unexpected success"
        }) { _, _, _ in XCTFail("Do not submit an API key during browser sign-in"); return "" }
        let openrouter = try XCTUnwrap(controls.first { $0.provider == .openrouter })
        openrouter.connectBrowser.performClick(nil)
        await Task.yield()
        XCTAssertFalse(openrouter.cancelConnection.isHidden)
        XCTAssertFalse(openrouter.connectKey.isEnabled)
        openrouter.cancelConnection.performClick(nil)
        for _ in 0..<100 where !openrouter.connectBrowser.isEnabled { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(openrouter.connectBrowser.isEnabled)
        XCTAssertTrue(openrouter.cancelConnection.isHidden)
        XCTAssertEqual(openrouter.status.stringValue, "Connection cancelled.")
        XCTAssertEqual(OpenRouterConnection.sessionAPIKey, "existing-fixture")
    }

    func testClosingSettingsCancelsBrowserSignIn() async throws {
        let controls = ProviderAccountControls.all(authorize: { _, _ in
            try await Task.sleep(nanoseconds: 60_000_000_000)
            return "Unexpected success"
        }) { _, _, _ in "" }
        let settings = SettingsWindowController(target: NSObject(), actions: [:], accounts: controls)
        let panel = try XCTUnwrap(settings.window)
        let openrouter = try XCTUnwrap(controls.first { $0.provider == .openrouter })
        openrouter.connectBrowser.performClick(nil)
        await Task.yield()
        panel.close()
        for _ in 0..<100 where !openrouter.connectBrowser.isEnabled { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(openrouter.connectBrowser.isEnabled)
        XCTAssertEqual(openrouter.status.stringValue, "Connection cancelled.")
    }

    func testAccountsContainsBrowserSignInAndAPIKeyConnection() async throws {
        var submissions: [String] = []
        var browserSignIns = 0
        let controls = ProviderAccountControls.all(authorize: { provider, status in
            XCTAssertEqual(provider, .openrouter)
            browserSignIns += 1
            status("Waiting for browser approval…")
            return "OpenRouter browser fixture connected"
        }) { provider, key, _ in
            XCTAssertEqual(provider, .openrouter)
            submissions.append(try XCTUnwrap(key))
            return "OpenRouter fixture connected"
        }
        let openrouter = try XCTUnwrap(controls.first { $0.provider == .openrouter })
        let suite = "OpenRouterSettingsTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsWindowController(target: NSObject(), actions: [:], accounts: controls,
            localModels: LocalModelRegistry(defaults: defaults, discover: { [] }))
        let panel = try XCTUnwrap(settings.window)
        defer { panel.close() }
        let content = try XCTUnwrap(panel.contentView)
        let navigation = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTableView }.first)
        let page = try XCTUnwrap((0..<navigation.numberOfRows).first { index in
            guard let view = settings.tableView(navigation, viewFor: navigation.tableColumns.first, row: index) else { return false }
            return descendants(view).compactMap { $0 as? NSTextField }.contains { $0.stringValue == "Accounts" }
        })
        navigation.selectRowIndexes(IndexSet(integer: page), byExtendingSelection: false)
        settings.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification, object: navigation))
        content.layoutSubtreeIfNeeded()
        let secureFields = descendants(content).compactMap { $0 as? NSSecureTextField }
        XCTAssertEqual(secureFields.count, AccountProvider.allCases.count)
        XCTAssertTrue(secureFields.contains { $0 === openrouter.keyField })
        XCTAssertTrue(openrouter.connectLocal.isHidden)
        XCTAssertFalse(descendants(content).contains { $0 === openrouter.connectLocal })
        XCTAssertEqual(openrouter.provider.dashboard.absoluteString, "https://openrouter.ai/settings/keys")
        XCTAssertNil(try openrouter.provider.executable(forAPIKey: "fixture-key"))
        XCTAssertTrue(descendants(content).contains { $0 === openrouter.connectBrowser })
        XCTAssertTrue(descendants(content).compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains("Keychain") })
        XCTAssertFalse((0..<navigation.numberOfRows).contains { index in
            guard let view = settings.tableView(navigation, viewFor: navigation.tableColumns.first, row: index) else { return false }
            return descendants(view).compactMap { $0 as? NSTextField }.contains { $0.stringValue == "OpenRouter" }
        }, "OpenRouter belongs in Accounts, not its own settings page")
        openrouter.connectBrowser.performClick(nil)
        for _ in 0..<20 where !openrouter.connectBrowser.isEnabled { await Task.yield() }
        XCTAssertEqual(browserSignIns, 1)
        XCTAssertEqual(openrouter.status.stringValue, "OpenRouter browser fixture connected")

        openrouter.keyField.stringValue = "  fixture-key  "
        openrouter.connectKey.performClick(nil)
        XCTAssertEqual(openrouter.keyField.stringValue, "")
        for _ in 0..<20 where !openrouter.connectKey.isEnabled { await Task.yield() }
        XCTAssertEqual(submissions, ["fixture-key"])
        XCTAssertEqual(openrouter.status.stringValue, "OpenRouter fixture connected")

        openrouter.keyField.scrollToVisible(openrouter.keyField.bounds)
        content.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            .write(to: URL(fileURLWithPath: "/tmp/thoughtstream-openrouter-settings.png"))
    }

    func testMissingOrMalformedKeyDoesNotReplaceAccount() async throws {
        let previous = AccountProvider.openrouter.currentKey
        defer { AccountProvider.openrouter.currentKey = previous }
        AccountProvider.openrouter.currentKey = "existing-fixture-key"
        for key in [nil, "", "contains spaces", "contains\nnewline"] as [String?] {
            do {
                _ = try await AccountProvider.openrouter.connect(apiKey: key, executable: nil,
                    sessions: { [] }, configureQueue: { _ in XCTFail("Invalid credentials must not stop chats") }, status: { _ in })
                XCTFail("An API key is required")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("API key"))
            }
            XCTAssertEqual(AccountProvider.openrouter.currentKey, "existing-fixture-key")
        }
    }

    func testOpenRouterCatalogIsDynamicAndAccountScoped() throws {
        let suite = "OpenRouterCatalogTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = ModelCatalog(defaults: defaults)
        XCTAssertTrue(catalog.models(for: .openrouter).isEmpty, "Do not claim unverified model availability")
        try catalog.add(id: "vendor/private-model", name: "My private model", for: .openrouter)
        catalog.update([
            ["model": "vendor/new-release", "displayName": "New release", "supportsTools": true],
            ["model": "vendor/new-release", "displayName": "Duplicate"],
            ["model": "another/text-model", "supportsTools": false]
        ], for: .openrouter)
        let restored = ModelCatalog(defaults: defaults)
        XCTAssertEqual(restored.models(for: .openrouter).compactMap(ModelCatalog.identifier),
            ["vendor/new-release", "another/text-model", "vendor/private-model"])
        XCTAssertEqual(restored.models(for: .openrouter).first?["supportsTools"] as? Bool, true)
        restored.update([], for: .openrouter)
        XCTAssertEqual(restored.models(for: .openrouter).count, 3, "Failed refresh keeps the previous catalog")
        restored.invalidateAvailability(for: .openrouter)
        XCTAssertEqual(restored.models(for: .openrouter).compactMap(ModelCatalog.identifier), ["vendor/private-model"])
        XCTAssertTrue(restored.needsRefresh(for: .openrouter))
    }

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
}
