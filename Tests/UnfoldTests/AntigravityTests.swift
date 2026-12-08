import XCTest
@testable import ThoughtStream

@MainActor
final class AntigravityTests: XCTestCase {
    func testPermissionsArePinnedAndResumeUsesExactConversation() throws {
        let args = GeminiConnection.arguments(model: "gemini-4-carbon", mode: .workspace, resume: "exact-id", antigravity: true)
        XCTAssertEqual(args.suffix(2), ["--conversation", "exact-id"])
        XCTAssertFalse(args.contains("--approval-mode"))
        XCTAssertFalse(args.contains("--dangerously-skip-permissions"))
        let settings = try XCTUnwrap(args.firstIndex(of: "--settings"))
        let json = try JSONSerialization.jsonObject(with: Data(args[settings + 1].utf8)) as! [String: String]
        XCTAssertEqual(json["agentMode"], "")
        XCTAssertEqual(json["toolPermission"], "request-review")
        XCTAssertTrue(GeminiConnection.arguments(model: "custom-model", mode: .fullAccess, resume: nil, antigravity: true).contains("--dangerously-skip-permissions"))
    }

    func testStreamingAttachmentsAndReopenedConversation() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = try fixture(root, behavior: "success")
        let session = Session(project: root, storageRoot: root, provider: .gemini)
        defer { session.stop() }
        try await session.connect(executable)
        let image = root.appendingPathComponent("quoted \" image.png")
        try Data([1, 2, 3]).write(to: image)
        try await session.send("Hello\nworld", attachments: [ChatAttachment(id: UUID(), name: "Image", path: image.path)])
        try await complete(session)
        XCTAssertEqual(session.thread, "agy:fixture-id")
        XCTAssertEqual(session.history.filter { $0.text == "Hello 🌍" && $0.isFinalResponse == true }.count, 1)
        XCTAssertTrue(session.history.contains { $0.kind == StreamKind.tool.rawValue && $0.text.contains("view_file") })
        let reopened = Session(project: root, id: session.id, thread: session.thread, storageRoot: root, provider: .gemini)
        defer { reopened.stop() }
        try await reopened.connect(executable)
        try await reopened.send("Follow up", model: "gemini-4-neon")
        try await complete(reopened)
        let calls = try String(contentsOf: root.appendingPathComponent("calls.jsonl")).split(separator: "\n").map {
            try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any]
        }
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls[0]["imageExists"] as? Bool, true)
        let first = try XCTUnwrap(calls[0]["args"] as? [String])
        let second = try XCTUnwrap(calls[1]["args"] as? [String])
        XCTAssertTrue(first.contains("--add-dir"))
        XCTAssertFalse(first.contains("--conversation"))
        XCTAssertEqual(second.suffix(2), ["--conversation", "fixture-id"])
        XCTAssertEqual(second[try XCTUnwrap(second.firstIndex(of: "--model")) + 1], "gemini-4-neon")
        XCTAssertEqual(reopened.history.filter { $0.text == "Hello 🌍" && $0.isFinalResponse == true }.count, 2)
    }

    func testResultOnlyFailureMissingResultAndInterruption() async throws {
        for behavior in ["result-only", "error", "missing-result", "interrupt"] {
            let root = try directory()
            defer { try? FileManager.default.removeItem(at: root) }
            let session = Session(project: root, storageRoot: root, provider: .gemini)
            defer { session.stop() }
            try await session.connect(fixture(root, behavior: behavior))
            try await session.send("Test")
            if behavior == "interrupt" { try await session.interrupt() }
            try await complete(session)
            let events = session.protocolSnapshot().filter { $0["method"] as? String == "turn/completed" }
            XCTAssertEqual(events.count, 1)
            let params = try XCTUnwrap(events.first?["params"] as? [String: Any])
            let turn = try XCTUnwrap(params["turn"] as? [String: Any])
            XCTAssertEqual(turn["status"] as? String, behavior == "result-only" ? "completed" : behavior == "interrupt" ? "interrupted" : "failed")
            if behavior == "result-only" { XCTAssertTrue(session.history.contains { $0.text == "Hello 🌍" && $0.isFinalResponse == true }) }
            if behavior == "error" {
                let error = try XCTUnwrap(turn["error"] as? [String: Any])
                XCTAssertTrue((error["message"] as? String)?.contains("Sign In with Google in Settings → Accounts → Gemini") == true)
                XCTAssertTrue((error["message"] as? String)?.contains("Authentication required") == true)
            }
            XCTAssertNil(session.retryDroppedTurn(status: "failed", error: "connection reset"))
        }
    }

    func testLiveGeminiRoundTripWhenExplicitlyEnabled() async throws {
        guard ProcessInfo.processInfo.environment["THOUGHTSTREAM_TEST_LIVE_GEMINI"] == "1" else {
            throw XCTSkip("Live account test is opt-in")
        }
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = Session(project: root, storageRoot: root, provider: .gemini)
        defer { session.stop() }
        try await session.connect(GeminiConnection.executable())
        let word = "GEMINI_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        try await session.send("Remember this token and reply with exactly it: \(word). Do not use tools.", model: "gemini-4-carbon")
        try await complete(session, attempts: 3000)
        XCTAssertTrue(session.history.contains { $0.isFinalResponse == true && $0.text.contains(word) })
        XCTAssertTrue(session.thread?.hasPrefix("agy:") == true)
        try await session.send("What token did I ask you to remember? Reply with exactly the token. Do not use tools.")
        try await complete(session, attempts: 3000)
        XCTAssertEqual(session.history.filter { $0.isFinalResponse == true && $0.text.contains(word) }.count, 2)
    }

    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AntigravityTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func complete(_ session: Session, attempts: Int = 250) async throws {
        for _ in 0..<attempts {
            if session.turn == nil { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("Gemini turn did not finish")
    }

    private func fixture(_ root: URL, behavior: String) throws -> URL {
        let url = root.appendingPathComponent("agy")
        let script = """
        #!/usr/bin/python3
        import json, os, re, sys, time
        lines = sys.stdin.read().splitlines()
        assert len(lines) == 1
        message = json.loads(lines[0])
        assert message['event'] == 'user'
        prompt = message['message']['content']
        images = re.findall(r'@"([^"\\n]+)"', prompt)
        with open('calls.jsonl', 'a') as log:
            log.write(json.dumps({'args': sys.argv[1:], 'imageExists': bool(images) and os.path.isfile(images[0])}) + '\\n')
        def emit(event):
            print(json.dumps(event, ensure_ascii=False), flush=True)
        def step(index, kind, state, **kwargs):
            emit({'event': 'step_update', 'step_update': dict(step_index=index, step_type=kind, state=state, **kwargs)})
        emit({'event': 'init', 'conversation_id': 'fixture-id'})
        behavior = '\(behavior)'
        if behavior == 'interrupt':
            time.sleep(30)
        elif behavior == 'error':
            emit({'event': 'result', 'result': {'status': 'ERROR', 'error': 'Authentication required'}})
            sys.exit(3)
        elif behavior == 'missing-result':
            sys.exit(0)
        else:
            if behavior != 'result-only':
                step(1, 'agent_response', 'DONE', text_delta='Checking the file.')
                step(2, 'tool', 'ACTIVE', tool_name='view_file', tool_info={'parameters': {'path': 'README.md'}})
                step(2, 'tool', 'DONE', tool_name='view_file', tool_info={'output': 'Fixture'})
                step(3, 'agent_response', 'ACTIVE', text_delta='Hello ')
                step(3, 'agent_response', 'DONE', text_delta='🌍')
            sys.stdout.write(json.dumps({'event': 'result', 'result': {'status': 'SUCCESS', 'response': 'Hello 🌍', 'conversation_id': 'fixture-id'}}))
            sys.stdout.flush()
        """
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }
}
