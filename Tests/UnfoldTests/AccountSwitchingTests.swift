import XCTest
@testable import ThoughtStream

@MainActor
final class AccountSwitchingTests: XCTestCase {
    func testInterruptedTurnBlocksAccountChangeUntilCompletionIsKnown() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let chat = Session(project: directory, thread: "existing-thread", storageRoot: directory,
                           turnWasInterrupted: true)
        defer { chat.stop() }

        XCTAssertNil(chat.turn, "The app has not yet recovered the live turn ID")
        XCTAssertFalse(chat.reconnectRequested, "The saved interruption alone must prevent a switch")
        try await assertSwitchRejected(chat, directory: directory)
        XCTAssertTrue(chat.turnWasInterrupted)

        chat.receive(["method": "turn/completed", "params": [
            "threadId": "existing-thread", "turn": ["id": "recovered-turn", "status": "completed"]
        ]])
        XCTAssertTrue(chat.canChangeAccount, "A confirmed completed turn no longer blocks account selection")
    }

    func testPendingReconnectionBlocksAccountChangeWithoutAnActiveTurnMarker() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let chat = Session(project: directory, thread: "existing-thread", storageRoot: directory)
        defer { chat.stop() }
        chat.reconnectRequested = true

        XCTAssertNil(chat.turn)
        XCTAssertFalse(chat.turnWasInterrupted)
        try await assertSwitchRejected(chat, directory: directory)
        XCTAssertTrue(chat.reconnectRequested, "Rejecting an account change must preserve recovery")

        chat.reconnectRequested = false
        XCTAssertTrue(chat.canChangeAccount)
    }

    func testEveryCloudProviderPreservesAnActiveChatWhenChangingKeys() async throws {
        for provider in AccountProvider.allCases {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let chat = Session(project: directory, thread: "existing-thread", storageRoot: directory,
                               provider: provider.agent)
            defer { chat.stop() }
            chat.turn = "active-turn"
            try await assertSwitchRejected(chat, directory: directory, provider: provider)
            XCTAssertEqual(chat.turn, "active-turn")
        }
    }

    func testClearingKeysDoesNotStopAnActiveGeminiOrGrokChat() async throws {
        for provider in [AccountProvider.gemini, .grok] {
            let previousKey = provider.currentKey
            defer { provider.currentKey = previousKey }
            provider.currentKey = "existing-fixture"
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let chat = Session(project: directory, thread: "existing-thread", storageRoot: directory,
                               provider: provider.agent)
            defer { chat.stop() }
            chat.turn = "active-turn"
            do {
                _ = try await provider.connect(apiKey: nil, executable: directory.appendingPathComponent("must-not-launch"),
                    sessions: { [chat] }, configureQueue: { _ in XCTFail("Stopped an active chat") }, status: { _ in })
                XCTFail("Clearing credentials must wait for the active turn")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("Finish the active"))
            }
            XCTAssertEqual(provider.currentKey, "existing-fixture")
            XCTAssertEqual(chat.turn, "active-turn")
        }
    }

    func testExistingGeminiOrGrokSignInClearsOnlyTheSelectedProviderKey() async throws {
        let oldGemini = AccountProvider.gemini.currentKey, oldGrok = AccountProvider.grok.currentKey
        let originalLogin = AccountProvider.gemini.prefersSignIn
        defer {
            AccountProvider.gemini.prefersSignIn = originalLogin
            AccountProvider.gemini.currentKey = oldGemini
            AccountProvider.grok.currentKey = oldGrok
        }
        AccountProvider.gemini.currentKey = "gemini-fixture"
        AccountProvider.grok.currentKey = "grok-fixture"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let chat = Session(project: directory, thread: "agy:existing-thread", storageRoot: directory, provider: .gemini)
        defer { chat.stop() }
        chat.report(.user, "Keep the original conversation")
        let history = chat.history
        var changed: [UUID] = []
        let result = try await AccountProvider.gemini.connect(apiKey: nil,
            executable: directory.appendingPathComponent("must-not-launch"), sessions: { [chat] },
            configureQueue: { changed.append($0.id) }, status: { _ in },
            signIn: { provider, _, _ in XCTAssertEqual(provider, .gemini) })
        XCTAssertNil(AccountProvider.gemini.currentKey)
        XCTAssertEqual(AccountProvider.grok.currentKey, "grok-fixture")
        XCTAssertEqual(changed, [chat.id])
        XCTAssertEqual(chat.thread, "agy:existing-thread")
        XCTAssertEqual(chat.history, history)
        XCTAssertEqual(result, "Signed in with Google.")
        XCTAssertTrue(AccountProvider.gemini.prefersSignIn)
    }

    private func assertSwitchRejected(_ chat: Session, directory: URL,
                                      provider: AccountProvider = .codex,
                                      file: StaticString = #filePath, line: UInt = #line) async throws {
        let previousKey = provider.currentKey
        defer { provider.currentKey = previousKey }
        provider.currentKey = "existing-account-fixture"
        chat.report(.user, "Keep this conversation")
        let history = chat.history

        do {
            _ = try await provider.connect(apiKey: "replacement-account-fixture",
                executable: directory.appendingPathComponent("must-not-launch"), sessions: { [chat] },
                configureQueue: { _ in XCTFail("Recovery queue was replaced", file: file, line: line) },
                status: { _ in XCTFail("Account verification started before the idle check", file: file, line: line) })
            XCTFail("The unresolved runtime must prevent an account change", file: file, line: line)
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Finish the active"),
                          "Expected the idle guard, received: \(error)", file: file, line: line)
        }
        XCTAssertEqual(provider.currentKey, "existing-account-fixture", file: file, line: line)
        XCTAssertEqual(chat.history, history, file: file, line: line)
        XCTAssertEqual(chat.thread, "existing-thread", file: file, line: line)
    }
}
