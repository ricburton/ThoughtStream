import Security
import XCTest
@testable import ThoughtStream

@MainActor
final class SavedAPIKeyTests: XCTestCase {
    private let keyProviders: [AccountProvider] = [.codex, .claude, .gemini, .grok, .ergo]

    func testEveryProviderAndServerHasItsOwnNonsynchronizedKeychainItem() throws {
        let keychain = KeychainFixture()
        let first = try XCTUnwrap(LocalRuntime.custom("https://api.example.test/tenant-a"))
        let second = try XCTUnwrap(LocalRuntime.custom("https://api.example.test/tenant-b"))
        var stores: [(name: String, store: SavedAPIKey)] = keyProviders.map {
            ($0.agent.rawValue, SavedAPIKey(provider: $0, operations: keychain.operations))
        }
        stores.append(("first", SavedAPIKey(server: first, operations: keychain.operations)))
        stores.append(("second", SavedAPIKey(server: second, operations: keychain.operations)))
        for (name, store) in stores {
            XCTAssertNil(try store.load())
            try store.save("synthetic-" + name)
        }
        for (name, store) in stores { XCTAssertEqual(try store.load(), "synthetic-" + name) }
        XCTAssertEqual(Set(keychain.items.keys), [
            "app.unfold.native.codex|default", "app.unfold.native.claude|default", "app.unfold.native.gemini|default",
            "app.unfold.native.grok|default", "app.unfold.native.ergo|default",
            "app.unfold.native.endpoint|https://api.example.test/tenant-a",
            "app.unfold.native.endpoint|https://api.example.test/tenant-b"
        ])
        XCTAssertFalse(keychain.items.keys.contains { $0.hasPrefix(OpenRouterCredentialStore.service) })
        XCTAssertTrue(keychain.queries.allSatisfy { $0[kSecAttrSynchronizable as String] as? Bool == false })
        XCTAssertTrue(keychain.queries.filter { $0[kSecReturnData as String] != nil }.allSatisfy {
            $0[kSecUseAuthenticationUI as String] as? String == kSecUseAuthenticationUIFail as String
        }, "Reading a key at launch must never open an authentication dialog")
        try stores[4].store.remove()
        XCTAssertNil(try stores[4].store.load())
        XCTAssertEqual(try stores[3].store.load(), "synthetic-grok")
    }

    func testFailuresNameTheKeyWithoutRevealingIt() throws {
        let keychain = KeychainFixture()
        keychain.failure = errSecInteractionNotAllowed
        XCTAssertThrowsError(try SavedAPIKey(provider: .ergo, operations: keychain.operations).save("synthetic-secret")) { error in
            XCTAssertEqual(error.localizedDescription, "Couldn’t save your Amazon Bedrock API key in Keychain. "
                + "Unlock your login keychain and reconnect in Settings → Accounts.")
        }
        let server = try XCTUnwrap(LocalRuntime.custom("https://api.example.test"))
        XCTAssertThrowsError(try SavedAPIKey(server: server, operations: keychain.operations).load()) { error in
            XCTAssertTrue(error.localizedDescription.contains("API key for " + server.name))
            XCTAssertTrue(error.localizedDescription.contains("Settings → Local Models"))
        }
        XCTAssertThrowsError(try SavedAPIKey(provider: .grok, operations: keychain.operations).save("two words")) { error in
            XCTAssertEqual(error.localizedDescription, "Enter the xAI API key without spaces or line breaks.")
        }
    }

    func testSavedKeysAreRestoredAtLaunchAndRemovedOnRequest() throws {
        for provider in keyProviders {
            let previousKey = provider.currentKey, previousNotice = provider.accountNotice
            defer { provider.currentKey = previousKey; provider.accountNotice = previousNotice }
            provider.currentKey = nil
            let store = MemoryCredentials(key: "saved-" + provider.agent.rawValue)
            provider.restoreSavedKey(using: store)
            XCTAssertEqual(provider.currentKey, "saved-" + provider.agent.rawValue)
            XCTAssertNil(provider.accountNotice)

            store.failure = true
            provider.restoreSavedKey(using: store)
            XCTAssertEqual(provider.currentKey, "saved-" + provider.agent.rawValue)
            XCTAssertEqual(provider.accountNotice, "Keychain is unavailable.")
            XCTAssertThrowsError(try provider.disconnect(using: store, sessions: [], configureQueue: { _ in }))
            XCTAssertEqual(provider.currentKey, "saved-" + provider.agent.rawValue, "A key that is still saved stays connected")

            store.failure = false
            let result = try provider.disconnect(using: store, sessions: [], configureQueue: { _ in })
            XCTAssertTrue(result.contains(provider.keyLabel))
            XCTAssertNil(store.key)
            XCTAssertNil(provider.currentKey)
            XCTAssertNil(provider.accountNotice)
            provider.restoreSavedKey(using: store)
            XCTAssertNil(provider.currentKey)
        }
    }

    func testReturningToAnExistingSignInForgetsTheSavedKey() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SavedAPIKeyTests-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for provider in [AccountProvider.gemini, .grok] {
            let previous = provider.currentKey
            let previousSignIn = provider.prefersSignIn
            defer {
                provider.currentKey = previous
                provider.prefersSignIn = previousSignIn
            }
            provider.currentKey = "saved-fixture"
            let chat = Session(project: directory, storageRoot: directory, provider: provider.agent)
            defer { chat.stop() }
            let store = MemoryCredentials(key: "saved-fixture")
            store.failure = true
            do {
                _ = try await provider.connect(apiKey: nil, executable: directory.appendingPathComponent("fixture-cli"), sessions: { [chat] },
                    configureQueue: { _ in XCTFail("A key that is still saved stays connected") }, status: { _ in }, signIn: { _, _, _ in }, credentials: store)
                XCTFail("A Keychain failure must be reported")
            } catch { XCTAssertEqual(error.localizedDescription, "Keychain is unavailable.") }
            XCTAssertEqual(provider.currentKey, "saved-fixture")

            store.failure = false
            var reconfigured = 0
            _ = try await provider.connect(apiKey: nil, executable: directory.appendingPathComponent("fixture-cli"), sessions: { [chat] },
                                           configureQueue: { _ in reconfigured += 1 }, status: { _ in }, signIn: { _, _, _ in }, credentials: store)
            XCTAssertNil(provider.currentKey)
            XCTAssertNil(store.key)
            XCTAssertEqual(reconfigured, 1)
        }
    }

    func testAccountsShowsASavedKeyAndOffersRemoval() async throws {
        let previous = AccountProvider.ergo.currentKey, previousNotice = AccountProvider.ergo.accountNotice
        defer { AccountProvider.ergo.currentKey = previous; AccountProvider.ergo.accountNotice = previousNotice }
        AccountProvider.ergo.currentKey = nil
        AccountProvider.ergo.accountNotice = nil
        var removed: [AccountProvider] = []
        func controls() throws -> ProviderAccountControls {
            try XCTUnwrap(ProviderAccountControls.all(disconnect: { provider in
                removed.append(provider)
                provider.currentKey = nil
                return "Removed fixture"
            }) { _, _, _ in "Fixture" }.first { $0.provider == .ergo })
        }
        let empty = try controls()
        XCTAssertTrue(empty.disconnectAccount.isHidden)
        XCTAssertEqual(empty.status.stringValue, AccountProvider.ergo.connectionHint)

        AccountProvider.ergo.accountNotice = "The saved Amazon Bedrock API key could not be read."
        XCTAssertEqual(try controls().status.stringValue, "The saved Amazon Bedrock API key could not be read.")
        AccountProvider.ergo.accountNotice = nil

        AccountProvider.ergo.currentKey = "saved-fixture"
        let connected = try controls()
        XCTAssertEqual(connected.status.stringValue, "Connected with your Amazon Bedrock API key.")
        XCTAssertEqual(connected.connectKey.title, "Update API Key")
        XCTAssertEqual(connected.disconnectAccount.title, "Remove Key")
        XCTAssertFalse(connected.disconnectAccount.isHidden)
        XCTAssertTrue(connected.disconnectAccount.isEnabled)
        connected.disconnectAccount.performClick(nil)
        XCTAssertEqual(removed, [.ergo])
        XCTAssertEqual(connected.status.stringValue, "Removed fixture")
        XCTAssertTrue(connected.disconnectAccount.isHidden)
        XCTAssertEqual(connected.connectKey.title, "Connect with API Key")
    }

    func testServerKeysReturnAfterRelaunchAndLeaveWithTheirServer() throws {
        let suite = "SavedAPIKeyTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var stores: [String: MemoryCredentials] = [:]
        let savedKey: @MainActor (LocalRuntime) -> OpenRouterCredentialStoring = { runtime in
            if let store = stores[runtime.baseURL.absoluteString] { return store }
            let store = MemoryCredentials(key: nil)
            stores[runtime.baseURL.absoluteString] = store
            return store
        }
        func launch() -> LocalModelRegistry {
            LocalModelRegistry(defaults: defaults, credentials: LocalEndpointCredentials(), savedKey: savedKey, discover: { [] })
        }
        let registry = launch()
        let first = try registry.addEndpoint("https://api.example.test/tenant-a", apiKey: "synthetic-first")
        let second = try registry.addEndpoint("https://api.example.test/tenant-b")
        XCTAssertEqual(stores[first.baseURL.absoluteString]?.key, "synthetic-first")
        XCTAssertNil(stores[second.baseURL.absoluteString]?.key)
        let saved = try JSONSerialization.data(withJSONObject: defaults.persistentDomain(forName: suite) ?? [:])
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("synthetic-"), "Keys belong in the Keychain only")

        let relaunched = launch()
        XCTAssertTrue(relaunched.hasAPIKey(for: first))
        XCTAssertFalse(relaunched.hasAPIKey(for: second))

        let store = try XCTUnwrap(stores[first.baseURL.absoluteString])
        store.failure = true
        XCTAssertThrowsError(try relaunched.setAPIKey("synthetic-replacement", for: first))
        XCTAssertThrowsError(try relaunched.setAPIKey(nil, for: first))
        XCTAssertEqual(store.key, "synthetic-first")
        XCTAssertTrue(relaunched.hasAPIKey(for: first), "A key that could not be changed in the Keychain stays in use")
        let credentials = LocalEndpointCredentials()
        store.failure = false
        _ = LocalModelRegistry(defaults: defaults, credentials: credentials, savedKey: savedKey, discover: { [] })
        XCTAssertEqual(credentials.key(for: first), "synthetic-first")

        try relaunched.setAPIKey("synthetic-replacement", for: first)
        XCTAssertEqual(store.key, "synthetic-replacement")
        relaunched.removeEndpoint(first)
        XCTAssertNil(store.key)
        XCTAssertFalse(launch().hasAPIKey(for: first))
    }
}

@MainActor
private final class MemoryCredentials: OpenRouterCredentialStoring {
    var key: String?
    var failure = false
    init(key: String?) { self.key = key }
    private func check() throws { if failure { throw CodexConnection.error("Keychain is unavailable.") } }
    func load() throws -> String? { try check(); return key }
    func save(_ key: String) throws { try check(); self.key = key }
    func remove() throws { try check(); key = nil }
}

/// Stands in for the Keychain, so these tests never touch the real one.
@MainActor
private final class KeychainFixture {
    var items: [String: Data] = [:]
    var queries: [[String: Any]] = []
    var failure: OSStatus?

    private func name(_ query: [String: Any]) -> String {
        "\(query[kSecAttrService as String] as? String ?? "")|\(query[kSecAttrAccount as String] as? String ?? "")"
    }
    private func record(_ query: [String: Any]) -> OSStatus? { queries.append(query); return failure }

    var operations: OpenRouterKeychainOperations {
        OpenRouterKeychainOperations(
            copyMatching: { [self] query in
                if let failure = record(query) { return (failure, nil) }
                guard let data = items[name(query)] else { return (errSecItemNotFound, nil) }
                return (errSecSuccess, data)
            },
            add: { [self] query in
                if let failure = record(query) { return failure }
                guard items[name(query)] == nil else { return errSecDuplicateItem }
                items[name(query)] = query[kSecValueData as String] as? Data
                return errSecSuccess
            },
            update: { [self] query, attributes in
                if let failure = record(query) { return failure }
                guard items[name(query)] != nil else { return errSecItemNotFound }
                items[name(query)] = attributes[kSecValueData as String] as? Data
                return errSecSuccess
            },
            delete: { [self] query in
                if let failure = record(query) { return failure }
                return items.removeValue(forKey: name(query)) == nil ? errSecItemNotFound : errSecSuccess
            })
    }
}
