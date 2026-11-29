import Foundation
import XCTest
@testable import ThoughtStream

final class ChatGPTLinkTests: XCTestCase {
    @MainActor
    private func withSession(provider: AgentProvider = .codex, thread: String? = nil, forkSource: String? = nil,
                             _ body: (Session) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("chatgpt-link-" + UUID().uuidString)
        let session = Session(project: root, thread: thread, storageRoot: root, provider: provider, forkSource: forkSource)
        defer { session.stop(); try? FileManager.default.removeItem(at: root) }
        try body(session)
    }

    @MainActor
    func testLinkUsesOriginalThreadRatherThanLocalSessionID() throws {
        let thread = "019c6e27-e55b-73d1-87d8-4e01f1f75043"
        try withSession(thread: thread) { session in
            let url = try XCTUnwrap(session.chatGPTURL)
            XCTAssertEqual(url.absoluteString, "codex://threads/" + thread)
            XCTAssertEqual(url.scheme, "codex")
            XCTAssertEqual(url.host, "threads")
            XCTAssertEqual(url.path, "/" + thread)
            XCTAssertFalse(url.absoluteString.contains(session.id.uuidString))
            XCTAssertEqual(session.thread, thread, "Computing a deep link must not alter the conversation")
        }
    }

    @MainActor
    func testDraftAndPendingForkHaveNoLinkUntilTheyHaveTheirOwnThread() throws {
        try withSession { session in
            XCTAssertNil(session.chatGPTURL)
            session.title = "Draft with a title"
            XCTAssertNil(session.chatGPTURL)
            session.forkSource = "source-thread"
            XCTAssertNil(session.chatGPTURL, "A pending fork must not open its parent's conversation")
            session.thread = "new-fork-thread"
            XCTAssertEqual(session.chatGPTURL?.absoluteString, "codex://threads/new-fork-thread")
            XCTAssertEqual(session.forkSource, "source-thread")
        }
    }

    @MainActor
    func testOtherProvidersNeverOpenAsCodexConversations() throws {
        for provider in AgentProvider.allCases where provider != .codex {
            try withSession(provider: provider, thread: "existing-thread") { session in
                XCTAssertNil(session.chatGPTURL, "Unexpected Codex link for \(provider)")
            }
        }
    }

    @MainActor
    func testUnsafeThreadSegmentsCannotChangeTheDeepLinkDestination() throws {
        try withSession { session in
            for thread in ["", " ", ".", "..", "abc/def", "abc\\def", "abc%2Fdef", "abc?query=1", "abc#fragment", "abc@elsewhere", "abc\n", "é", String(repeating: "a", count: 129)] {
                session.thread = thread
                XCTAssertNil(session.chatGPTURL, "Unsafe thread segment accepted: \(thread.debugDescription)")
            }
            session.thread = "thr_ABC-123"
            XCTAssertEqual(session.chatGPTURL?.absoluteString, "codex://threads/thr_ABC-123")
        }
    }
}
