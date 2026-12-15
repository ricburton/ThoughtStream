import XCTest
@testable import ThoughtStream

@MainActor
final class OpenRouterAccountTests: XCTestCase {
    func testSaveFailureKeepsPreviousAccountAndIdleTransport() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let oldKey = OpenRouterConnection.sessionAPIKey
        defer { OpenRouterConnection.sessionAPIKey = oldKey }
        OpenRouterConnection.sessionAPIKey = "previous-key"
        let chat = Session(project: root, storageRoot: root, provider: .openrouter)
        defer { chat.stop() }
        chat.ready = true
        let store = MemoryOpenRouterCredentials(key: "previous-key")
        store.saveFailure = true
        var verified = false
        do {
            _ = try await AccountProvider.openrouter.connect(apiKey: "new-key", executable: nil,
                sessions: { [chat] }, configureQueue: { _ in XCTFail("Do not reconnect after a save failure") },
                status: { _ in }, credentials: store, verifyOpenRouterKey: { _ in verified = true })
            XCTFail("Keychain failure must be reported")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Keychain")) }
        XCTAssertTrue(verified)
        XCTAssertTrue(chat.ready)
        XCTAssertEqual(OpenRouterConnection.sessionAPIKey, "previous-key")
        XCTAssertEqual(store.key, "previous-key")
    }

    func testSuccessfulConnectionSavesBeforeSwitchingAndRestoresAfterRelaunch() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let oldKey = OpenRouterConnection.sessionAPIKey, oldNotice = OpenRouterConnection.accountNotice
        defer { OpenRouterConnection.sessionAPIKey = oldKey; OpenRouterConnection.accountNotice = oldNotice }
        OpenRouterConnection.sessionAPIKey = "previous-key"
        let chat = Session(project: root, storageRoot: root, provider: .openrouter)
        defer { chat.stop() }
        chat.ready = true
        let store = MemoryOpenRouterCredentials(key: "previous-key")
        store.beforeSave = {
            XCTAssertTrue(chat.ready)
            XCTAssertEqual(OpenRouterConnection.sessionAPIKey, "previous-key")
        }
        var reconnected = false
        _ = try await AccountProvider.openrouter.connect(apiKey: "new-key", executable: nil,
            sessions: { [chat] }, configureQueue: { _ in
                reconnected = true
                XCTAssertFalse(chat.ready)
                XCTAssertEqual(OpenRouterConnection.sessionAPIKey, "new-key")
            }, status: { _ in }, credentials: store, verifyOpenRouterKey: { key in XCTAssertEqual(key, "new-key") })
        XCTAssertTrue(reconnected)
        XCTAssertEqual(store.key, "new-key")
        OpenRouterConnection.sessionAPIKey = nil
        AccountProvider.openrouter.restoreSavedKey(using: store)
        XCTAssertEqual(OpenRouterConnection.sessionAPIKey, "new-key")
        XCTAssertNil(OpenRouterConnection.accountNotice)
    }

    func testTaskStartingDuringVerificationPreventsAccountReplacement() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let oldKey = OpenRouterConnection.sessionAPIKey
        defer { OpenRouterConnection.sessionAPIKey = oldKey }
        OpenRouterConnection.sessionAPIKey = "previous-key"
        let chat = Session(project: root, storageRoot: root, provider: .openrouter)
        defer { chat.turn = nil; chat.stop() }
        let store = MemoryOpenRouterCredentials(key: "previous-key")
        do {
            _ = try await AccountProvider.openrouter.connect(apiKey: "new-key", executable: nil,
                sessions: { [chat] }, configureQueue: { _ in XCTFail("The active chat must remain intact") },
                status: { _ in }, credentials: store, verifyOpenRouterKey: { _ in chat.turn = "active-turn" })
            XCTFail("Changing an active account must fail")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Finish the active")) }
        XCTAssertEqual(chat.turn, "active-turn")
        XCTAssertEqual(store.key, "previous-key")
        XCTAssertEqual(OpenRouterConnection.sessionAPIKey, "previous-key")
    }

    func testDisconnectFailurePreservesConnectionAndSuccessRemovesSavedKey() throws {
        let oldKey = OpenRouterConnection.sessionAPIKey, oldNotice = OpenRouterConnection.accountNotice
        defer { OpenRouterConnection.sessionAPIKey = oldKey; OpenRouterConnection.accountNotice = oldNotice }
        OpenRouterConnection.sessionAPIKey = "previous-key"
        let store = MemoryOpenRouterCredentials(key: "previous-key")
        store.removeFailure = true
        XCTAssertThrowsError(try AccountProvider.openrouter.disconnect(using: store, sessions: [], configureQueue: { _ in }))
        XCTAssertEqual(OpenRouterConnection.sessionAPIKey, "previous-key")
        store.removeFailure = false
        _ = try AccountProvider.openrouter.disconnect(using: store, sessions: [], configureQueue: { _ in })
        XCTAssertNil(store.key)
        XCTAssertNil(OpenRouterConnection.sessionAPIKey)
        AccountProvider.openrouter.restoreSavedKey(using: store)
        XCTAssertNil(OpenRouterConnection.sessionAPIKey)
    }

    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("OpenRouterAccountTests-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}

@MainActor
private final class MemoryOpenRouterCredentials: OpenRouterCredentialStoring {
    var key: String?
    var saveFailure = false
    var removeFailure = false
    var beforeSave: (() -> Void)?
    init(key: String?) { self.key = key }
    func load() throws -> String? { key }
    func save(_ key: String) throws {
        beforeSave?()
        if saveFailure { throw CodexConnection.error("Keychain is unavailable.") }
        self.key = key
    }
    func remove() throws {
        if removeFailure { throw CodexConnection.error("Keychain is unavailable.") }
        key = nil
    }
}
