import AppKit
import XCTest
@testable import ThoughtStream

@MainActor
final class GrokTests: XCTestCase {
    func testCatalogPrefersGrok47AndKeepsCustomModels() throws {
        let suite = "GrokTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = ModelCatalog(defaults: defaults)
        XCTAssertEqual(catalog.models(for: .grok).compactMap(ModelCatalog.identifier).first, "grok-4.7")
        XCTAssertEqual(InferenceSettings.load(from: defaults, provider: .grok).effort, "xhigh")
        try catalog.add(id: "grok-future", name: "Future Grok", for: .grok)
        catalog.update(GrokConnection.parseModels("  - grok-4.6\n  * grok-4.7 (default)\n"), for: .grok)
        let restored = ModelCatalog(defaults: defaults)
        let ids = restored.models(for: .grok).compactMap(ModelCatalog.identifier)
        XCTAssertTrue(ids.contains("grok-4.7"))
        XCTAssertTrue(ids.contains("grok-4.6"))
        XCTAssertTrue(ids.contains("grok-future"))
        XCTAssertFalse(restored.models(for: .codex).contains { ModelCatalog.identifier($0)?.hasPrefix("grok") == true })
        let selected = InferenceSettings(model: "grok-4.6", effort: "high", tier: "default")
        selected.save(to: defaults, provider: .grok)
        XCTAssertEqual(InferenceSettings.load(from: defaults, provider: .grok), selected)
        XCTAssertEqual(InferenceSettings.load(from: defaults).model, InferenceSettings.preferred.model)

        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = Session(project: root, storageRoot: root, provider: .grok)
        session.setInferenceSettings(selected)
        let workspace = WorkspaceWindow(restoredSessions: [session], stateStore: WorkspaceStateStore(url: root.appendingPathComponent("workspace.json")), modelCatalog: restored)
        defer { workspace.stopAll(); workspace.window?.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let controls = descendants(try XCTUnwrap(workspace.window?.contentView)).compactMap { $0 as? NSPopUpButton }
        let picker = try XCTUnwrap(controls.first { $0.accessibilityLabel() == "Model" })
        XCTAssertNotNil(controls.first { $0.accessibilityLabel() == "Agent provider" }?.item(withTitle: "Grok"))
        XCTAssertEqual(controls.first { $0.accessibilityLabel() == "Reasoning effort" }?.isHidden, false)
        XCTAssertEqual(controls.first { $0.accessibilityLabel() == "Speed" }?.isHidden, true)
        XCTAssertNotNil(picker.item(withTitle: "Grok 4.7"))
        XCTAssertEqual(picker.selectedItem?.representedObject as? String, "grok-4.6")
    }

    func testModelListingParserReadsTheCLIMarkers() {
        let listing = """
        You are using XAI_API_KEY.

        Default model: grok-4.7

        Available models:
          * grok-4.7 (default)
          - grok-4.7-build-fast
          - grok-4.6
        """
        let records = GrokConnection.parseModels(listing)
        XCTAssertEqual(records.compactMap(ModelCatalog.identifier), ["grok-4.7", "grok-4.7-build-fast", "grok-4.6"])
        XCTAssertEqual(records.first?["displayName"] as? String, "Grok 4.7")
        let efforts = (records.first?["supportedReasoningEfforts"] as? [[String: Any]])?.compactMap { $0["reasoningEffort"] as? String }
        XCTAssertEqual(efforts, InferenceSettings.grokEfforts)
    }

    func testPermissionEffortAndResumeFlags() {
        let restricted = GrokConnection.arguments(model: "grok-4.7", effort: "xhigh", mode: .workspace, resume: nil, promptJSON: nil, attachmentDirectory: nil)
        XCTAssertEqual(restricted[restricted.firstIndex(of: "--permission-mode")! + 1], "default")
        XCTAssertEqual(restricted[restricted.firstIndex(of: "--effort")! + 1], "xhigh")
        XCTAssertEqual(restricted.suffix(2), ["--verbatim", "-p"])
        XCTAssertFalse(restricted.contains("--resume"))
        XCTAssertFalse(restricted.contains("bypassPermissions"))
        let full = GrokConnection.arguments(model: "grok-4.6", effort: "high", mode: .fullAccess, resume: "exact-id", promptJSON: "{\"type\":\"acp\"}", attachmentDirectory: URL(fileURLWithPath: "/tmp/shots"))
        XCTAssertEqual(full[full.firstIndex(of: "--permission-mode")! + 1], "bypassPermissions")
        XCTAssertEqual(full[full.firstIndex(of: "--resume")! + 1], "exact-id")
        XCTAssertTrue(full.contains("--prompt-json"))
        XCTAssertFalse(full.contains("--add-dir"), "A resumed session cannot gain a new directory")
        XCTAssertFalse(full.contains("-p"))
    }

    func testStreamingToolsImagesAndModelChangeResumeExactSession() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = try fixture(root, behavior: "success")
        let session = Session(project: root, storageRoot: root, provider: .grok)
        defer { session.stop() }
        try await session.connect(executable)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("calls.jsonl").path), "Connect must not submit a prompt")
        let image = root.appendingPathComponent("shot.png")
        try Data([1, 2, 3]).write(to: image)
        try await session.send("Describe the image", attachments: [ChatAttachment(id: UUID(), name: "Image", path: image.path)], model: "grok-4.7", effort: "xhigh")
        XCTAssertNotNil(session.turn)
        try await waitForCompletion(session)
        XCTAssertEqual(session.thread, "fixture-session")
        XCTAssertTrue(session.history.contains { $0.text == "Hello 🌍" && $0.isFinalResponse == true })
        XCTAssertTrue(session.history.contains { $0.kind == StreamKind.tool.rawValue && $0.text.contains("read_file") })
        XCTAssertTrue(session.history.contains { $0.kind == StreamKind.reasoning.rawValue && $0.text.contains("Looking") })
        try await session.send("Follow-up", model: "grok-4.6", effort: "high")
        try await waitForCompletion(session)
        let calls = try String(contentsOf: root.appendingPathComponent("calls.jsonl"), encoding: .utf8).split(separator: "\n").map {
            try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any]
        }
        let first = try XCTUnwrap(calls[0]["arguments"] as? [String])
        let second = try XCTUnwrap(calls[1]["arguments"] as? [String])
        XCTAssertFalse(first.contains("--resume"))
        XCTAssertEqual(first[try XCTUnwrap(first.firstIndex(of: "--model")) + 1], "grok-4.7")
        XCTAssertEqual(first[try XCTUnwrap(first.firstIndex(of: "--effort")) + 1], "xhigh")
        let payload = try XCTUnwrap(calls[0]["promptJSON"] as? String)
        XCTAssertTrue(payload.contains("\"mimeType\":\"image\\/png\"") || payload.contains("\"mimeType\":\"image/png\""))
        XCTAssertTrue(payload.contains("Describe the image"))
        XCTAssertEqual(second[try XCTUnwrap(second.firstIndex(of: "--resume")) + 1], "fixture-session")
        XCTAssertEqual(second[try XCTUnwrap(second.firstIndex(of: "--model")) + 1], "grok-4.6")
        XCTAssertEqual(session.history.filter { $0.text == "Hello 🌍" }.count, 2, "Deltas must be reconciled exactly once")
        session.stop()
        let restored = Session(project: root, id: session.id, thread: session.thread, storageRoot: root, provider: .grok)
        defer { restored.stop() }
        try await restored.connect(executable)
        try await restored.send("After reopening")
        try await waitForCompletion(restored)
        XCTAssertEqual(restored.inferenceSettings.model, "grok-4.6")
    }

    func testOversizedImagesArePassedAsProjectFiles() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = Session(project: root, storageRoot: root, provider: .grok)
        defer { session.stop() }
        try await session.connect(fixture(root, behavior: "success"))
        let image = root.appendingPathComponent("large.png")
        try Data(repeating: 7, count: 600_000).write(to: image)
        try await session.send("Look", attachments: [ChatAttachment(id: UUID(), name: "Large", path: image.path)], model: "grok-4.7")
        try await waitForCompletion(session)
        let calls = try String(contentsOf: root.appendingPathComponent("calls.jsonl"), encoding: .utf8).split(separator: "\n").map {
            try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any]
        }
        let arguments = try XCTUnwrap(calls[0]["arguments"] as? [String])
        XCTAssertTrue(arguments.contains("-p"))
        XCTAssertFalse(arguments.contains("--prompt-json"))
        XCTAssertTrue(arguments.contains("--add-dir"))
        XCTAssertTrue((calls[0]["prompt"] as? String)?.contains("Attached image:") == true)
    }

    func testFailureAndInterruptionCompleteWithoutAutomaticResend() async throws {
        for behavior in ["error", "missing-result", "interrupt"] {
            let root = try temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let session = Session(project: root, storageRoot: root, provider: .grok)
            defer { session.stop() }
            try await session.connect(fixture(root, behavior: behavior))
            try await session.send("Test")
            if behavior == "interrupt" { try await session.interrupt() }
            try await waitForCompletion(session)
            let completed = session.protocolSnapshot().filter { $0["method"] as? String == "turn/completed" }
            XCTAssertEqual(completed.count, 1)
            let params = try XCTUnwrap(completed.first?["params"] as? [String: Any])
            let turn = try XCTUnwrap(params["turn"] as? [String: Any])
            XCTAssertEqual(turn["status"] as? String, behavior == "interrupt" ? "interrupted" : "failed")
            session.resendCandidate = try session.outbox.enqueue(text: "Do not duplicate", attachments: [], settings: session.inferenceSettings)
            XCTAssertNil(session.retryDroppedTurn(status: "failed", error: "connection reset"))
        }
    }

    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("GrokTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
    private func waitForCompletion(_ session: Session) async throws {
        for _ in 0..<250 {
            if session.turn == nil { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("Grok fixture did not complete")
    }
    private func fixture(_ root: URL, behavior: String) throws -> URL {
        let url = root.appendingPathComponent("grok.py")
        let script = """
        #!/usr/bin/python3
        import json, os, sys, time
        for name in ["GROK_TELEMETRY_ENABLED", "GROK_TELEMETRY_TRACE_UPLOAD", "GROK_TELEMETRY_MIXPANEL_ENABLED", "GROK_EXTERNAL_OTEL", "GROK_FEEDBACK_ENABLED"]:
            assert os.environ[name] == "0"
        prompt = sys.stdin.read()
        encoded = None
        if "--prompt-json" in sys.argv:
            encoded = sys.argv[sys.argv.index("--prompt-json") + 1]
        with open("calls.jsonl", "a") as log:
            log.write(json.dumps({"arguments": sys.argv[1:], "prompt": prompt, "promptJSON": encoded}) + "\\n")
        def emit(value):
            print(json.dumps(value, ensure_ascii=False), flush=True)
        behavior = "\(behavior)"
        if behavior == "interrupt":
            time.sleep(30)
        elif behavior == "error":
            emit({"type": "error", "message": "Model is unavailable for this account"})
            sys.exit(1)
        elif behavior == "missing-result":
            sys.exit(0)
        else:
            emit({"type": "thought", "data": "Looking"})
            emit({"type": "tool_call", "toolCallId": "tool-1", "toolName": "read_file", "status": "in_progress", "rawInput": {"path": "README.md"}})
            emit({"type": "tool_call_update", "toolCallId": "tool-1", "status": "completed", "rawOutput": {"text": "Fixture"}})
            emit({"type": "text", "data": "Hello "})
            data = (json.dumps({"type": "text", "data": "🌍"}, ensure_ascii=False) + "\\n").encode()
            split = data.index("🌍".encode()) + 1
            sys.stdout.buffer.write(data[:split]); sys.stdout.buffer.flush()
            time.sleep(0.03)
            sys.stdout.buffer.write(data[split:]); sys.stdout.buffer.flush()
            sys.stdout.write(json.dumps({"type": "end", "stopReason": "end_turn", "sessionId": "fixture-session"}))
            sys.stdout.flush()
        """
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }
}
