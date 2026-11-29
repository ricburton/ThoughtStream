import AppKit
import XCTest
@testable import ThoughtStream

/// A used-up allowance is told in the conversation, not only in the logs.
final class UsageLimitNoticeTests: XCTestCase {
    private static let codexLimit = "You’ve hit your usage limit. Visit https://chatgpt.com/settings/usage to purchase more credits or try again at Nov 30th, 2026 2:01 AM."
    private static let claudeLimit = "You've hit your 5-hour limit · resets 2pm (America/Denver) · out of usage credits"

    func testAllowanceErrorsAreRecognisedAndPassingFaultsAreNot() {
        for text in [Self.codexLimit, Self.claudeLimit, "You've hit your weekly limit · resets Mon 9am", "Claude AI usage limit reached|1795726800",
                     "Credit balance is too low", "You exceeded your current quota, please check your plan and billing details.",
                     "5-hour limit reached ∙ resets 3pm", "Rate limit reached"] {
            XCTAssertTrue(UsageLimitNotice.matches(text), text)
        }
        for text in ["stream disconnected before completion", "429 Too Many Requests", "Invalid API key", "Overloaded", "Model not found",
                     "API Error: Can't reach the API server — check your internet or DNS (ENOTFOUND)", "",
                     "{\n  \"error\" : {\n    \"message\" : \"You’ve hit your usage limit.\"\n  }\n}"] {
            XCTAssertFalse(UsageLimitNotice.matches(text), text)
        }
        XCTAssertTrue(UsageLimitNotice.isShown(StreamRecord(kind: StreamKind.error.rawValue, text: Self.claudeLimit)))
        // A reply that discusses limits is an ordinary reply.
        XCTAssertFalse(UsageLimitNotice.isShown(StreamRecord(kind: StreamKind.system.rawValue, text: Self.claudeLimit)))
    }

    @MainActor
    func testWeeklyAndSessionLimitsAreNeverRetriedAsTransient() {
        for text in [Self.claudeLimit, "You've hit your weekly limit · resets Mon 9am", "You've hit your session limit · resets 10:29pm"] {
            XCTAssertFalse(MessageOutbox.isTransientFailure(message: text), text)
        }
    }

    @MainActor
    func testCodexLimitAppearsOnceInJustChatWithItsLink() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let session = Session(project: root, storageRoot: root)
        let column = ChatColumn()
        let window = NSWindow(contentViewController: column)
        window.isReleasedWhenClosed = false
        defer { session.stop(); window.close(); try? FileManager.default.removeItem(at: root) }
        window.setContentSize(NSSize(width: 520, height: 700))
        column.display(session)
        column.setDisplayMode(.justChat)
        session.report(.user, "Summarize the flight plan")
        session.receive(["method": "turn/started", "params": ["turn": ["id": "t"]]])
        let error: [String: Any] = ["additionalDetails": NSNull(), "codexErrorInfo": "usageLimitExceeded", "message": Self.codexLimit]
        session.receive(["method": "error", "params": ["error": error, "threadId": "thread", "turnId": "t", "willRetry": false]])
        session.receive(["method": "turn/completed", "params": ["turn": ["id": "t", "status": "failed", "error": error]]])
        // Another failure keeps to the logs.
        session.receive(["method": "turn/started", "params": ["turn": ["id": "t2"]]])
        session.receive(["method": "turn/completed", "params": ["turn": ["id": "t2", "status": "failed", "error": ["message": "Model not found"]]]])
        try await Task.sleep(nanoseconds: 150_000_000)

        let errors = session.history.filter { $0.kind == StreamKind.error.rawValue }
        XCTAssertEqual(errors.map(\.text), [Self.codexLimit, "Model not found"], "The limit is said once, in words")
        let transcript = column.conversation.transcript
        let shown = transcript.string
        XCTAssertTrue(column.stream.view.isHidden)
        XCTAssertEqual(shown.components(separatedBy: Self.codexLimit).count - 1, 1, shown)
        XCTAssertTrue(shown.contains(UsageLimitNotice.title))
        XCTAssertFalse(shown.contains("Model not found"))
        XCTAssertFalse(shown.contains("codexErrorInfo"))
        XCTAssertEqual(column.conversation.records.map(\.kind), [StreamKind.user.rawValue, StreamKind.error.rawValue])
        let address = (shown as NSString).range(of: "https://chatgpt.com/settings/usage")
        XCTAssertNotEqual(address.location, NSNotFound)
        XCTAssertEqual(transcript.textStorage?.attribute(.link, at: address.location, effectiveRange: nil) as? URL,
                       URL(string: "https://chatgpt.com/settings/usage"))
        // Asking again while still over the limit is answered again.
        session.report(.user, "Try once more")
        session.receive(["method": "turn/started", "params": ["turn": ["id": "t3"]]])
        session.receive(["method": "turn/completed", "params": ["turn": ["id": "t3", "status": "failed", "error": error]]])
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(transcript.string.components(separatedBy: Self.codexLimit).count - 1, 2)
        // Reopening the chat shows the same conversation.
        column.conversation.replace(session.history)
        XCTAssertEqual(column.conversation.records.filter { $0.kind == StreamKind.error.rawValue }.count, 2)
    }

    @MainActor
    func testClaudeLimitIsAnErrorNoticeNotAStandInReply() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = Session(project: root, storageRoot: root, provider: .claude)
        defer { session.stop() }
        let runtime = ClaudeConnection()
        runtime.onEvent = { session.receive($0) }
        session.receive(["method": "turn/started", "params": ["turn": ["id": "t"]]])
        runtime.receive(["type": "assistant", "api_error": "usage_limit_reached", "error": "rate_limit", "is_api_error_message": true,
                         "message": ["id": "m", "model": "<synthetic>", "role": "assistant", "content": [["type": "text", "text": Self.claudeLimit]]]])
        runtime.receive(["type": "result", "subtype": "success", "api_error": "usage_limit_reached", "is_error": true, "result": Self.claudeLimit])
        XCTAssertNil(session.turn)
        XCTAssertFalse(session.history.contains { $0.kind == StreamKind.prose.rawValue })
        XCTAssertEqual(session.history.filter { $0.kind == StreamKind.error.rawValue }.map(\.text), [Self.claudeLimit])
        let conversation = ConversationView(frame: NSRect(x: 0, y: 0, width: 480, height: 600))
        conversation.replace(session.history)
        XCTAssertEqual(conversation.records.map(\.text), [Self.claudeLimit])
        // Any other stand-in reply is left as it was.
        session.receive(["method": "turn/started", "params": ["turn": ["id": "t2"]]])
        runtime.receive(["type": "assistant", "api_error": "connection_failed", "is_api_error_message": true,
                         "message": ["id": "m2", "content": [["type": "text", "text": "API Error: Connection dropped (ECONNRESET)."]]]])
        XCTAssertTrue(session.history.contains { $0.kind == StreamKind.prose.rawValue && $0.text == "API Error: Connection dropped (ECONNRESET)." })
    }

    @MainActor
    func testHistorySavedWithBothTheReplyAndTheErrorShowsTheLimitOnce() {
        let conversation = ConversationView(frame: NSRect(x: 0, y: 0, width: 480, height: 600))
        let saved = [
            StreamRecord(kind: StreamKind.user.rawValue, text: "What can we improve?"),
            StreamRecord(kind: StreamKind.prose.rawValue, text: Self.claudeLimit, itemID: "m"),
            StreamRecord(kind: StreamKind.error.rawValue, text: Self.claudeLimit),
            StreamRecord(kind: StreamKind.system.rawValue, text: "Turn failed.")
        ]
        conversation.replace(saved)
        XCTAssertEqual(conversation.records.map(\.kind), [StreamKind.user.rawValue, StreamKind.prose.rawValue])
        XCTAssertEqual(conversation.transcript.string.components(separatedBy: Self.claudeLimit).count - 1, 1)
        // Streaming the same pair arrives at the same conversation.
        let live = ConversationView(frame: NSRect(x: 0, y: 0, width: 480, height: 600))
        for record in saved { live.append(record, merging: false) }
        XCTAssertEqual(live.records, conversation.records)
    }

    func testClaudeTranscriptReadsAStandInLimitReplyAsTheError() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("project")
        let folder = ClaudeHistory.directory(project, root: root)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let id = UUID().uuidString
        let rows: [[String: Any]] = [
            ["type": "user", "uuid": "u", "cwd": project.path, "message": ["content": "Hello Claude"]],
            ["type": "assistant", "uuid": "a", "cwd": project.path, "isApiErrorMessage": true, "error": "rate_limit",
             "message": ["id": "m", "model": "<synthetic>", "content": [["type": "text", "text": Self.claudeLimit]]]],
            ["type": "assistant", "uuid": "b", "cwd": project.path, "message": ["id": "n", "content": [["type": "text", "text": "Rate limit reached is what the log said."]]]]
        ]
        var bytes = Data()
        for row in rows { bytes.append(try JSONSerialization.data(withJSONObject: row)); bytes.append(10) }
        try bytes.write(to: folder.appendingPathComponent(id + ".jsonl"))
        let records = try ClaudeHistory.transcript(id, project: project, root: root)
        XCTAssertEqual(records.map(\.kind), [StreamKind.user.rawValue, StreamKind.error.rawValue, StreamKind.prose.rawValue])
    }
}
