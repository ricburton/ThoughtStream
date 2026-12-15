import Foundation
import XCTest
@testable import ThoughtStream

final class ErgoSessionTests: XCTestCase {
    @MainActor
    func testErgoUsesDedicatedRuntimeAndDefaultSettingsWithoutOpenAIAccountCalls() async throws {
        try await withRuntime { root, executable in
            let session = Session(project: root, storageRoot: root, provider: .ergo)
            defer { session.stop() }
            try await session.connect(executable, persistentRuntime: false)
            XCTAssertTrue(session.ready)
            let authenticated = try await session.isAuthenticated()
            XCTAssertFalse(authenticated, "Starting a local runtime does not prove Bedrock accepted its API key")
            try await session.send("Explain this project.")

            let launch = try Self.readObject(root.appendingPathComponent("launch.json"))
            XCTAssertEqual(launch["codexHome"] as? String, root.appendingPathComponent("ErgoCodex").path)
            XCTAssertEqual(launch["region"] as? String, "us-west-2")
            XCTAssertEqual(launch["hasBedrockKey"] as? Bool, true)
            XCTAssertEqual(launch["hasOpenAIKey"] as? Bool, false)
            let arguments = try XCTUnwrap(launch["arguments"] as? [String])
            XCTAssertTrue(arguments.contains("model_provider=\"thoughtstream-ergo\""))
            XCTAssertFalse(arguments.contains("--listen"))

            let calls = try Self.requests(root)
            Self.assertNoOpenAIAccountCalls(calls)
            let start = try Self.parameters("thread/start", in: calls)
            XCTAssertEqual(start["model"] as? String, "global.amazon.ergo-1.0")
            XCTAssertEqual((start["config"] as? [String: Any])?["model_reasoning_effort"] as? String, "max")
            XCTAssertEqual(start["serviceTier"] as? String, "default")
            let turn = try Self.parameters("turn/start", in: calls)
            XCTAssertEqual(turn["model"] as? String, "global.amazon.ergo-1.0")
            XCTAssertEqual(turn["effort"] as? String, "max")
            XCTAssertEqual(turn["serviceTier"] as? String, "default")
            XCTAssertFalse(String(describing: session.protocolEvents).contains("ergo-session-fixture"))
        }
    }

    @MainActor
    func testResumeAndForkKeepErgoProviderAndConversationSettings() async throws {
        try await withRuntime { root, executable in
            let selected = InferenceSettings(model: "us.amazon.ergo-1.0", effort: "high", tier: "default")
            let session = Session(project: root, thread: "saved-ergo", storageRoot: root, provider: .ergo)
            defer { session.stop() }
            session.setInferenceSettings(selected)
            try await session.connect(executable, persistentRuntime: false)
            try await session.send("Continue the previous task.")
            session.receive(["method": "turn/completed", "params": ["turn": ["id": "ergo-turn", "status": "completed"]]])
            let fork = try await session.fork()
            defer { fork.stop() }
            XCTAssertEqual(fork.provider, .ergo)
            XCTAssertEqual(fork.thread, "forked-ergo")
            XCTAssertEqual(fork.inferenceSettings, selected)
            try await fork.connect(executable, persistentRuntime: false)
            try await fork.send("Continue in this fork.")

            let calls = try Self.requests(root)
            Self.assertNoOpenAIAccountCalls(calls)
            let resumes = calls.filter { $0["method"] as? String == "thread/resume" }
                .compactMap { $0["params"] as? [String: Any] }
            XCTAssertEqual(resumes.compactMap { $0["threadId"] as? String }, ["saved-ergo", "forked-ergo"])
            for resume in resumes {
                XCTAssertNil(resume["model"], "Reattaching must preserve the saved thread model")
                XCTAssertNil(resume["serviceTier"])
            }
            let turns = calls.filter { $0["method"] as? String == "turn/start" }
                .compactMap { $0["params"] as? [String: Any] }
            XCTAssertEqual(turns.count, 2)
            for turn in turns {
                XCTAssertEqual(turn["model"] as? String, selected.model)
                XCTAssertEqual(turn["effort"] as? String, selected.effort)
                XCTAssertEqual(turn["serviceTier"] as? String, "default")
            }
        }
    }

    @MainActor
    func testImagesAreRejectedBeforeCreatingAThreadOrSendingContent() async throws {
        try await withRuntime { root, executable in
            let session = Session(project: root, storageRoot: root, provider: .ergo)
            defer { session.stop() }
            try await session.connect(executable, persistentRuntime: false)
            let image = root.appendingPathComponent("image.png")
            try Data([0]).write(to: image)
            let attachment = ChatAttachment(id: UUID(), name: "image.png", path: image.path)
            XCTAssertThrowsError(try session.enqueueChat("Describe this image.", attachments: [attachment], settings: session.inferenceSettings))
            XCTAssertTrue(session.outbox.messages.isEmpty)
            do {
                try await session.send("Describe this image.", attachments: [attachment])
                XCTFail("Ergo must not submit unsupported image input")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("text only"))
            }
            let calls = try Self.requests(root)
            XCTAssertFalse(calls.contains { ["thread/start", "turn/start", "turn/steer"].contains($0["method"] as? String ?? "") })
            XCTAssertFalse(session.history.contains { $0.kind == StreamKind.user.rawValue })
        }
    }

    @MainActor
    func testErgoRejectsBaseModelIDAndDisabledReasoningWithoutSubmission() async throws {
        try await withRuntime { root, executable in
            let session = Session(project: root, storageRoot: root, provider: .ergo)
            defer { session.stop() }
            try await session.connect(executable, persistentRuntime: false)
            for settings in [
                InferenceSettings(model: "amazon.ergo-1.0", effort: "max", tier: "default"),
                InferenceSettings(model: "global.amazon.ergo-1.0", effort: "none", tier: "default")
            ] {
                do {
                    try await session.send("Do not send invalid settings.", model: settings.model, effort: settings.effort)
                    XCTFail("Invalid Ergo settings must be rejected")
                } catch {
                    XCTAssertTrue(error.localizedDescription.contains("Amazon Ergo"))
                }
            }
            XCTAssertFalse(try Self.requests(root).contains { $0["method"] as? String == "turn/start" })
        }
    }

    @MainActor
    func testQueuedErgoMessageUsesItsModelAndStandardTierExactlyOnce() async throws {
        try await withRuntime { root, executable in
            let monitor = ConnectivityMonitor(usesSystemEvents: false, probe: { true })
            let session = Session(project: root, storageRoot: root, provider: .ergo)
            defer { session.stop(); monitor.stop() }
            let selected = InferenceSettings(model: "global.amazon.ergo-1.0", effort: "max", tier: "ultrafast")
            try session.enqueueChat("Queued Ergo task", attachments: [], settings: selected)
            session.configureMessageQueue(connectivity: monitor) {
                try await session.connect(executable, persistentRuntime: false)
            }
            let deadline = Date().addingTimeInterval(8)
            while session.outbox.pending != nil, session.outbox.pending?.state != .blocked, Date() < deadline {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            XCTAssertNil(session.outbox.pending)
            let calls = try Self.requests(root)
            Self.assertNoOpenAIAccountCalls(calls)
            XCTAssertEqual(calls.filter { $0["method"] as? String == "turn/start" }.count, 1)
            let turn = try Self.parameters("turn/start", in: calls)
            XCTAssertEqual(turn["model"] as? String, selected.model)
            XCTAssertEqual(turn["effort"] as? String, selected.effort)
            XCTAssertEqual(turn["serviceTier"] as? String, "default")
        }
    }

    @MainActor
    func testWorkspaceQueueConnectsErgoWithoutOpenAIAuthenticationGate() async throws {
        try await withRuntime { root, executable in
            let defaults = UserDefaults.standard
            let previousPath = defaults.object(forKey: "codexPath")
            defaults.set(executable.path, forKey: "codexPath")
            defer { defaults.set(previousPath, forKey: "codexPath") }
            let session = Session(project: root, storageRoot: root, provider: .ergo)
            let workspace = WorkspaceWindow(restoredSessions: [session],
                                            stateStore: WorkspaceStateStore(url: root.appendingPathComponent("workspace.json")))
            let monitor = ConnectivityMonitor(usesSystemEvents: false, probe: { true })
            defer { workspace.stopAll(); workspace.window?.close(); monitor.stop() }
            // Exercise the connection closure installed by the actual workspace,
            // rather than supplying a fixture that bypasses the account gate.
            let connect = try XCTUnwrap(session.queueConnection)
            session.stopMessageQueue() // Detach the workspace's shared monitor before replacing it.
            session.configureMessageQueue(connectivity: monitor, connect: connect)
            try session.enqueueChat("Send through the Ergo workspace queue", attachments: [],
                                    settings: InferenceSettings(model: "global.amazon.ergo-1.0", effort: "max", tier: "default"))
            let deadline = Date().addingTimeInterval(8)
            while session.outbox.pending != nil, session.outbox.pending?.state != .blocked, Date() < deadline {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            XCTAssertNil(session.outbox.pending, session.outbox.pending?.detail ?? "The workspace should submit this message")
            let calls = try Self.requests(root)
            Self.assertNoOpenAIAccountCalls(calls)
            XCTAssertEqual(calls.filter { $0["method"] as? String == "turn/start" }.count, 1)
        }
    }

    @MainActor
    private func withRuntime(_ test: @MainActor (URL, URL) async throws -> Void) async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else { throw XCTSkip("Python fixture unavailable") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("runtime")
        try Self.runtime.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let originalErgoKey = ErgoConnection.sessionAPIKey
        let originalCodexKey = CodexConnection.sessionAPIKey
        let defaults = UserDefaults.standard
        let keys = ["thoughtstream.ergo.model", "thoughtstream.ergo.effort"]
        let previous = keys.map { defaults.object(forKey: $0) }
        defer {
            ErgoConnection.sessionAPIKey = originalErgoKey
            CodexConnection.sessionAPIKey = originalCodexKey
            for (key, value) in zip(keys, previous) { defaults.set(value, forKey: key) }
        }
        for key in keys { defaults.removeObject(forKey: key) }
        ErgoConnection.sessionAPIKey = "ergo-session-fixture"
        CodexConnection.sessionAPIKey = "unrelated-openai-session-fixture"
        try await test(root, executable)
    }

    private static func readObject(_ url: URL) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    private static func requests(_ root: URL) throws -> [[String: Any]] {
        try String(contentsOf: root.appendingPathComponent("requests.jsonl"))
            .split(separator: "\n").map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
    }

    private static func parameters(_ method: String, in requests: [[String: Any]]) throws -> [String: Any] {
        try XCTUnwrap(requests.first { $0["method"] as? String == method }?["params"] as? [String: Any])
    }

    private static func assertNoOpenAIAccountCalls(_ requests: [[String: Any]], file: StaticString = #filePath, line: UInt = #line) {
        let forbidden = ["model/list", "account/read", "account/login/start", "account/rateLimits/read"]
        XCTAssertFalse(requests.contains { forbidden.contains($0["method"] as? String ?? "") }, file: file, line: line)
    }

    private static let runtime = #"""
#!/usr/bin/python3
import json, os, pathlib, sys
root = pathlib.Path(__file__).parent
with (root / 'launch.json').open('w') as log:
    json.dump({'arguments': sys.argv[1:], 'codexHome': os.environ.get('CODEX_HOME'),
               'region': os.environ.get('AWS_REGION'),
               'hasBedrockKey': bool(os.environ.get('AWS_BEARER_TOKEN_BEDROCK')),
               'hasOpenAIKey': bool(os.environ.get('OPENAI_API_KEY') or os.environ.get('CODEX_API_KEY'))}, log)
for line in sys.stdin:
    request = json.loads(line)
    with (root / 'requests.jsonl').open('a') as log:
        log.write(json.dumps(request) + '\n')
    if 'id' not in request:
        continue
    method = request['method']
    params = request.get('params', {})
    result = {}
    if method == 'config/read':
        result = {'config': {'model_provider': 'thoughtstream-ergo', 'web_search': 'disabled',
            'shell_environment_policy': {'exclude': ['AWS_BEARER_TOKEN_BEDROCK']},
            'model_providers': {'thoughtstream-ergo': {'base_url': 'https://bedrock-runtime.us-west-2.amazonaws.com/openai/v1',
                'env_key': 'AWS_BEARER_TOKEN_BEDROCK', 'wire_api': 'responses', 'requires_openai_auth': False}}}}
    elif method == 'project/list':
        result = {'data': [{'id': 'ergo-project', 'name': 'Ergo fixture', 'roots': [{'path': str(root)}]}]}
    elif method in ('thread/start', 'thread/resume', 'thread/read', 'thread/fork'):
        thread = 'forked-ergo' if method == 'thread/fork' else params.get('threadId', 'ergo-thread')
        result = {'thread': {'id': thread, 'historyMode': 'legacy', 'turns': []}}
    elif method == 'turn/start':
        result = {'turn': {'id': 'ergo-turn'}}
    elif method != 'initialize':
        print(json.dumps({'id': request['id'], 'error': {'code': -1, 'message': 'Unexpected fixture method: ' + method}}), flush=True)
        continue
    print(json.dumps({'id': request['id'], 'result': result}), flush=True)
"""#
}
