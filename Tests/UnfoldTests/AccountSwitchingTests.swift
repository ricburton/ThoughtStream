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

    private func assertSwitchRejected(_ chat: Session, directory: URL,
                                      file: StaticString = #filePath, line: UInt = #line) async throws {
        let provider = AccountProvider.codex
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
