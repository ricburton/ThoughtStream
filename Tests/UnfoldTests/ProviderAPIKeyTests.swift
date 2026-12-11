import XCTest
import Darwin
@testable import ThoughtStream

@MainActor
final class ProviderAPIKeyTests: XCTestCase {
    private var configuration: URLSessionConfiguration {
        let value = URLSessionConfiguration.ephemeral
        value.protocolClasses = [ProviderKeyFixture.self]
        return value
    }

    func testMetadataChecksUseHeadersAndDoNotExposeRejectedKeys() async throws {
        try await GeminiConnection.checkAPIKey("accepted-fixture", configuration: configuration)
        try await GrokConnection.checkAPIKey("accepted-fixture", configuration: configuration)
        for provider in ["Gemini", "Grok"] {
            do {
                if provider == "Gemini" {
                    try await GeminiConnection.checkAPIKey("rejected-fixture", configuration: configuration)
                } else {
                    try await GrokConnection.checkAPIKey("rejected-fixture", configuration: configuration)
                }
                XCTFail("A rejected key must fail")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("rejected"))
                XCTAssertFalse(error.localizedDescription.contains("rejected-fixture"))
                XCTAssertFalse(error.localizedDescription.contains("provider-response-secret"))
            }
        }
    }

    func testModelDiscoveryPaginatesAndFiltersNonChatModels() async throws {
        let gemini = try await GeminiConnection.models(apiKey: "accepted-fixture", configuration: configuration)
        XCTAssertEqual(gemini.compactMap(ModelCatalog.identifier), ["gemini-first", "gemini-second"])
        let grok = try await GrokConnection.models(apiKey: "accepted-fixture", configuration: configuration)
        XCTAssertEqual(grok.compactMap(ModelCatalog.identifier), ["grok-first"])
    }

    func testRepeatedGeminiPageFailsInsteadOfReturningPartialCatalog() async throws {
        do {
            _ = try await GeminiConnection.models(apiKey: "repeating-page-fixture", configuration: configuration)
            XCTFail("A repeating page token must not silently truncate the catalog")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("incomplete"))
        }
    }

    func testExplicitKeysOverrideRoutesAndExistingLoginEnvironmentIsPreservedWithoutAKey() {
        let base = ["GOOGLE_API_KEY": "other", "GOOGLE_GEMINI_BASE_URL": "https://gateway.invalid",
                    "GOOGLE_GENAI_USE_VERTEXAI": "true", "GEMINI_API_KEY_BASE_URL": "https://gateway.invalid",
                    "GROK_HOME": "/old", "GROK_AUTH_TOKEN": "login", "GROK_CONFIG": "/config",
                    "GROK_CODE_XAI_API_KEY": "other", "GROK_XAI_API_BASE_URL": "https://gateway.invalid", "PATH": "/bin"]
        let gemini = GeminiConnection.environment(for: "selected", inheriting: base)
        XCTAssertEqual(gemini["GEMINI_API_KEY"], "selected")
        XCTAssertEqual(gemini["GOOGLE_API_KEY"], "")
        XCTAssertEqual(gemini["GOOGLE_GEMINI_BASE_URL"], "")
        XCTAssertEqual(gemini["GEMINI_API_KEY_BASE_URL"], "")
        XCTAssertEqual(gemini["GOOGLE_GENAI_USE_VERTEXAI"], "false")
        XCTAssertEqual(GeminiConnection.environment(for: nil, inheriting: base), base)
        let grok = GrokConnection.environment(for: "selected", runtimeDirectory: URL(fileURLWithPath: "/runtime"), inheriting: base)
        XCTAssertEqual(grok["XAI_API_KEY"], "selected")
        XCTAssertEqual(grok["GROK_HOME"], "/runtime")
        XCTAssertEqual(grok["GROK_XAI_API_BASE_URL"], "https://api.x.ai/v1")
        XCTAssertNil(grok["GROK_AUTH_TOKEN"])
        XCTAssertNil(grok["GROK_CONFIG"])
        XCTAssertNil(grok["GROK_CODE_XAI_API_KEY"])
        XCTAssertEqual(GrokConnection.environment(for: nil, inheriting: base), base)
    }

    func testGeminiRuntimeContainsNoKeyAndRefusesToReplaceManagedSettings() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = root.appendingPathComponent("managed.json")
        let runtime = try GeminiConnection.apiRuntime(resume: nil, root: root.appendingPathComponent("runtime"))
        try GeminiConnection.prepareAPIKeyRuntime(runtime, project: root, systemSettings: managed)
        let settings = runtime.directory.appendingPathComponent(".gemini/settings.json")
        let value = try JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as! [String: Any]
        let auth = (value["security"] as? [String: Any])?["auth"] as? [String: Any]
        XCTAssertEqual(auth?["selectedType"] as? String, "gemini-api-key")
        XCTAssertEqual(auth?["enforcedType"] as? String, "gemini-api-key")
        XCTAssertEqual(auth?["useExternal"] as? Bool, false)
        XCTAssertFalse(String(decoding: try Data(contentsOf: settings), as: UTF8.self).contains("GEMINI_API_KEY"))
        let resumed = try GeminiConnection.apiRuntime(resume: runtime.sessionID("provider:session"), root: root.appendingPathComponent("runtime"))
        XCTAssertEqual(resumed.directory, runtime.directory)
        XCTAssertEqual(resumed.resume, "provider:session")
        try Data("{\"security\":{\"auth\":{\"enforcedType\":\"oauth-personal\"}}}".utf8).write(to: managed)
        XCTAssertThrowsError(try GeminiConnection.prepareAPIKeyRuntime(runtime, project: root, systemSettings: managed))
        let inherited = ["GEMINI_CLI_SYSTEM_SETTINGS_PATH": managed.path]
        XCTAssertEqual(GeminiConnection.systemSettingsURL(in: inherited), managed)
        XCTAssertThrowsError(try GeminiConnection.apiRuntime(resume: "agy:existing", root: root))
        XCTAssertThrowsError(try GeminiConnection.apiRuntime(resume: "gemini-existing", root: root))
        XCTAssertThrowsError(try GeminiConnection.apiRuntime(resume: "gemini-api:../other:session", root: root))
        try FileManager.default.removeItem(at: managed)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".gemini"), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: root.appendingPathComponent(".gemini/settings.json"))
        XCTAssertThrowsError(try GeminiConnection.prepareAPIKeyRuntime(runtime, project: root, systemSettings: managed))
    }

    func testGrokRuntimePreservesExactSessionAndRejectsOtherAuthenticationRoutes() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try GrokConnection.apiRuntime(resume: nil, root: root)
        try GrokConnection.prepareAPIKeyRuntime(first, model: "grok-fixture")
        let resumed = try GrokConnection.apiRuntime(resume: first.sessionID("provider:session"), root: root)
        XCTAssertEqual(resumed.directory, first.directory)
        XCTAssertEqual(resumed.resume, "provider:session")
        let config = try String(contentsOf: first.directory.appendingPathComponent("config.toml"), encoding: .utf8)
        XCTAssertTrue(config.contains("env_key = \"XAI_API_KEY\""))
        XCTAssertTrue(config.contains("https://api.x.ai/v1"))
        XCTAssertFalse(config.contains("accepted-fixture"))
        XCTAssertThrowsError(try GrokConnection.apiRuntime(resume: "existing-login-session", root: root))
        XCTAssertThrowsError(try GrokConnection.apiRuntime(resume: "grok-api:../../elsewhere:session", root: root))
        XCTAssertThrowsError(try GrokConnection.prepareAPIKeyRuntime(first, model: "bad\"\n[auth]"))
    }

    func testGeminiCapturesKeyForTheWholeTurnAndRedactsEveryEvent() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let old = GeminiConnection.sessionAPIKey
        defer { GeminiConnection.sessionAPIKey = old }
        GeminiConnection.sessionAPIKey = "active-key-fixture"
        let connection = GeminiConnection(apiRuntimeRoot: root.appendingPathComponent("runtime"))
        defer { connection.stop() }
        var session: String?, events: [[String: Any]] = []
        connection.onSession = { session = $0 }
        connection.onEvent = { events.append($0) }
        try connection.send("fixture", attachments: [], executable: fixture(root, provider: "gemini"), project: root,
                            model: "gemini-fixture", resume: nil)
        GeminiConnection.sessionAPIKey = "replacement-key-fixture"
        try await waitUntil { events.contains { $0["method"] as? String == "turn/completed" } }
        let serialized = String(decoding: try JSONSerialization.data(withJSONObject: events), as: UTF8.self)
        XCTAssertFalse(serialized.contains("active-key-fixture"))
        XCTAssertTrue(serialized.contains("[redacted]"))
        let id = try XCTUnwrap(session)
        XCTAssertTrue(id.hasPrefix("gemini-api:"))
        XCTAssertTrue(id.hasSuffix(":fixture-session"))
        let record = try calls(root).first!
        XCTAssertEqual(record["keyPresent"] as? Bool, true)
        XCTAssertEqual(record["keyInArguments"] as? Bool, false)
        XCTAssertEqual(record["apiAuthSelected"] as? Bool, true)
        XCTAssertEqual(record["keyInSettings"] as? Bool, false)
        events = []
        GeminiConnection.sessionAPIKey = "active-key-fixture"
        try connection.send("second", attachments: [], executable: fixture(root, provider: "gemini"), project: root,
                            model: "gemini-fixture", resume: id)
        try await waitUntil { events.contains { $0["method"] as? String == "turn/completed" } }
        let records = try calls(root)
        XCTAssertEqual(records[0]["runtime"] as? String, records[1]["runtime"] as? String)
        XCTAssertEqual(records[1]["resume"] as? String, "fixture-session")
        GeminiConnection.sessionAPIKey = nil
        XCTAssertThrowsError(try connection.send("third", attachments: [], executable: root.appendingPathComponent("gemini.py"),
                                                project: root, model: "gemini-fixture", resume: id))
    }

    func testGeminiAPIConnectPreservesDiscoveredCatalog() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let old = GeminiConnection.sessionAPIKey
        defer { GeminiConnection.sessionAPIKey = old }
        GeminiConnection.sessionAPIKey = "catalog-fixture"
        let catalog = ModelCatalog(defaults: nil)
        catalog.update([["model": "gemini-api-only"]], for: .gemini)
        let session = Session(project: root, storageRoot: root, provider: .gemini)
        defer { session.stop() }
        session.onModels = { catalog.update($0, for: .gemini) }
        try await session.connect(root.appendingPathComponent("must-not-launch"))
        XCTAssertTrue(catalog.models(for: .gemini).contains { ModelCatalog.identifier($0) == "gemini-api-only" })
    }

    func testGrokInspectsWithoutAKeyThenResumesTheSameAPIRuntimeAndRedactsEvents() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let old = GrokConnection.sessionAPIKey
        defer { GrokConnection.sessionAPIKey = old }
        let executable = try fixture(root, provider: "grok")
        let connection = GrokConnection(apiRuntimeRoot: root.appendingPathComponent("runtime"))
        defer { connection.stop() }
        var session: String?, events: [[String: Any]] = []
        connection.onSession = { session = $0 }
        connection.onEvent = { events.append($0) }
        GrokConnection.sessionAPIKey = "active-key-fixture"
        try await connection.send("first", attachments: [], executable: executable, project: root, model: "grok-fixture", effort: "high", resume: nil)
        GrokConnection.sessionAPIKey = "replacement-key-fixture"
        try await waitUntil { events.contains { $0["method"] as? String == "turn/completed" } }
        let id = try XCTUnwrap(session)
        XCTAssertTrue(id.hasPrefix("grok-api:"))
        XCTAssertTrue(id.hasSuffix(":fixture-session"))
        let serialized = String(decoding: try JSONSerialization.data(withJSONObject: events), as: UTF8.self)
        XCTAssertFalse(serialized.contains("active-key-fixture"))
        XCTAssertTrue(serialized.contains("[redacted]"))
        events = []
        GrokConnection.sessionAPIKey = "active-key-fixture"
        try await connection.send("second", attachments: [], executable: executable, project: root, model: "grok-fixture", effort: "high", resume: id)
        try await waitUntil { events.contains { $0["method"] as? String == "turn/completed" } }
        let records = try calls(root)
        let inspections = records.filter { $0["inspect"] as? Bool == true }
        XCTAssertEqual(inspections.count, 2)
        XCTAssertTrue(inspections.allSatisfy { $0["keyPresent"] as? Bool == false })
        let launches = records.filter { $0["inspect"] as? Bool == false }
        XCTAssertEqual(launches.count, 2)
        XCTAssertEqual(launches[0]["runtime"] as? String, launches[1]["runtime"] as? String)
        XCTAssertEqual(launches[1]["resume"] as? String, "fixture-session")
        XCTAssertTrue(launches.allSatisfy { $0["keyPresent"] as? Bool == true && $0["keyInArguments"] as? Bool == false })
        GrokConnection.sessionAPIKey = nil
        do {
            try await connection.send("third", attachments: [], executable: executable, project: root,
                                      model: "grok-fixture", effort: "high", resume: id)
            XCTFail("API sessions cannot resume with a CLI sign-in")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Reconnect an API key")) }
    }

    func testGrokManagedConfigurationBlocksInferenceBeforeSupplyingKey() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let old = GrokConnection.sessionAPIKey
        defer { GrokConnection.sessionAPIKey = old }
        GrokConnection.sessionAPIKey = "active-key-fixture"
        let connection = GrokConnection(apiRuntimeRoot: root.appendingPathComponent("runtime"))
        defer { connection.stop() }
        let executable = try fixture(root, provider: "grok", managed: true)
        do {
            try await connection.send("never sent", attachments: [], executable: executable, project: root,
                                      model: "grok-fixture", effort: "high", resume: nil)
            XCTFail("Managed configuration must block API inference")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Additional Grok configuration")) }
        let records = try calls(root)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0]["inspect"] as? Bool, true)
        XCTAssertEqual(records[0]["keyPresent"] as? Bool, false)
    }

    func testGrokPreflightYieldsMainActorAndRejectsConcurrentSend() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let old = GrokConnection.sessionAPIKey
        defer { GrokConnection.sessionAPIKey = old }
        GrokConnection.sessionAPIKey = "preflight-fixture"
        let connection = GrokConnection(apiRuntimeRoot: root.appendingPathComponent("runtime"))
        defer { connection.stop() }
        let executable = try fixture(root, provider: "grok", inspectionBehavior: "wait")
        var completed = false
        connection.onEvent = { if $0["method"] as? String == "turn/completed" { completed = true } }
        let sending = Task {
            try await connection.send("first", attachments: [], executable: executable, project: root,
                                      model: "grok-fixture", effort: "high", resume: nil)
        }
        defer { sending.cancel() }
        try await waitUntil { FileManager.default.fileExists(atPath: root.appendingPathComponent("inspection.ready").path) }
        // Only this main-actor code can release the child. A blocking preflight times out.
        do {
            try await connection.send("duplicate", attachments: [], executable: executable, project: root,
                                      model: "grok-fixture", effort: "high", resume: nil)
            XCTFail("A second send must wait for the first preflight")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Wait for Grok")) }
        try Data().write(to: root.appendingPathComponent("inspection.release"))
        try await sending.value
        try await waitUntil { completed }
        XCTAssertEqual(try calls(root).filter { $0["inspect"] as? Bool == false }.count, 1)
    }

    func testGrokPreflightCancellationReapsChildAndNeverLaunchesInference() async throws {
        for stopConnection in [false, true] {
            let root = try temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let old = GrokConnection.sessionAPIKey
            defer { GrokConnection.sessionAPIKey = old }
            GrokConnection.sessionAPIKey = "preflight-fixture"
            let connection = GrokConnection(apiRuntimeRoot: root.appendingPathComponent("runtime"))
            defer { connection.stop() }
            let executable = try fixture(root, provider: "grok", inspectionBehavior: "ignore-term")
            let sending = Task {
                try await connection.send("never sent", attachments: [], executable: executable, project: root,
                                          model: "grok-fixture", effort: "high", resume: nil)
            }
            defer { sending.cancel() }
            try await waitUntil { FileManager.default.fileExists(atPath: root.appendingPathComponent("inspection.ready").path) }
            let cancellationStarted = Date()
            if stopConnection { connection.stop() } else { sending.cancel() }
            do { try await sending.value; XCTFail("Cancelled preflight must not launch inference") }
            catch is CancellationError {}
            catch { XCTFail("Expected cancellation, received \(error)") }
            XCTAssertLessThan(Date().timeIntervalSince(cancellationStarted), 3)
            let pid = try XCTUnwrap(Int32(String(contentsOf: root.appendingPathComponent("inspection.pid"), encoding: .utf8)))
            let alive = kill(pid, 0), processError = errno
            XCTAssertEqual(alive, -1, "Cancellation must reap the child even when it ignores SIGTERM")
            XCTAssertEqual(processError, ESRCH)
            let records = try calls(root)
            XCTAssertEqual(records.count, 1)
            XCTAssertEqual(records[0]["inspect"] as? Bool, true)
            XCTAssertEqual(records[0]["keyPresent"] as? Bool, false)
        }
    }

    func testGrokPreflightTimeoutReapsChildThatIgnoresTermination() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try GrokConnection.apiRuntime(resume: nil, root: root.appendingPathComponent("runtime"))
        try GrokConnection.prepareAPIKeyRuntime(runtime, model: "grok-fixture")
        // A cold Python startup on a hosted Mac can consume the whole timeout.
        // Record the PID and key check with shell builtins before stalling that same PID.
        let executable = root.appendingPathComponent("stalled-inspection")
        let script = """
        #!/bin/sh
        set -e
        test "$1" = inspect
        trap '' TERM
        present=false
        if [ -n "${XAI_API_KEY:-}" ]; then present=true; fi
        printf '{"keyPresent":%s}\\n' "$present" > calls.jsonl
        printf %s "$$" > inspection.pid
        exec /bin/sleep 10
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let environment = GrokConnection.environment(for: "preflight-fixture", runtimeDirectory: runtime.directory,
                                                       inheriting: ["PATH": "/usr/bin:/bin"])
        let started = Date()
        do {
            try await GrokConnection.validateAPIKeyConfiguration(executable: executable, project: root, runtime: runtime,
                                                                 environment: environment,
                                                                 inspection: ProviderMetadataCommand(timeout: 2))
            XCTFail("A stalled preflight must time out")
        } catch { XCTAssertTrue(error.localizedDescription.contains("timed out")) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 4)
        let pid = try XCTUnwrap(Int32(String(contentsOf: root.appendingPathComponent("inspection.pid"), encoding: .utf8)))
        let alive = kill(pid, 0), processError = errno
        XCTAssertEqual(alive, -1)
        XCTAssertEqual(processError, ESRCH)
        XCTAssertEqual(try calls(root).first?["keyPresent"] as? Bool, false)
    }

    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ProviderAPIKeyTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<250 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("API-key fixture did not complete")
    }

    private func calls(_ root: URL) throws -> [[String: Any]] {
        try String(contentsOf: root.appendingPathComponent("calls.jsonl"), encoding: .utf8).split(separator: "\n").map {
            try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any]
        }
    }

    private func fixture(_ root: URL, provider: String, managed: Bool = false, inspectionBehavior: String = "ready") throws -> URL {
        let url = root.appendingPathComponent(provider + ".py")
        let script = """
        #!/usr/bin/python3
        import json, os, pathlib, signal, sys, time
        provider = '\(provider)'
        key = os.environ.get('GEMINI_API_KEY' if provider == 'gemini' else 'XAI_API_KEY', '')
        inspecting = sys.argv[1:2] == ['inspect']
        record = {'inspect': inspecting, 'keyPresent': bool(key), 'keyInArguments': bool(key) and any(key in a for a in sys.argv)}
        if provider == 'grok':
            record['runtime'] = os.environ['GROK_HOME']
            record['resume'] = sys.argv[sys.argv.index('--resume') + 1] if '--resume' in sys.argv else None
        else:
            record['runtime'] = os.environ['GEMINI_CLI_HOME']
            record['resume'] = sys.argv[sys.argv.index('--resume') + 1] if '--resume' in sys.argv else None
            with open(os.path.join(os.environ['GEMINI_CLI_HOME'], '.gemini/settings.json')) as settings:
                raw = settings.read()
                record['apiAuthSelected'] = json.loads(raw)['security']['auth']['selectedType'] == 'gemini-api-key'
                record['keyInSettings'] = bool(key) and key in raw
        with open('calls.jsonl', 'a') as log:
            log.write(json.dumps(record) + '\\n')
        def emit(value):
            print(json.dumps(value), flush=True)
        if inspecting:
            behavior = '\(inspectionBehavior)'
            if behavior == 'ignore-term':
                signal.signal(signal.SIGTERM, signal.SIG_IGN)
            pathlib.Path('inspection.pid').write_text(str(os.getpid()))
            pathlib.Path('inspection.ready').touch()
            deadline = time.monotonic() + 6
            while behavior == 'ignore-term' or behavior == 'wait' and not pathlib.Path('inspection.release').exists():
                if time.monotonic() > deadline:
                    sys.exit(3)
                time.sleep(0.01)
            layers = [{'path': os.path.join(os.environ['GROK_HOME'], 'config.toml')}]
            if \(managed ? "True" : "False"):
                layers.append({'path': '/managed/config.toml'})
            emit({'configSources': {'layers': layers}})
            sys.exit(0)
        sys.stdin.read()
        sys.stderr.write(key + '\\n')
        if provider == 'gemini':
            emit({'type': 'init', 'session_id': 'fixture-session'})
            emit({'type': 'tool_use', 'tool_id': 'tool', 'tool_name': 'fixture', 'parameters': {'nested': [key]}})
            emit({'type': 'error', 'message': key})
            emit({'type': 'result', 'status': 'error', 'error': {'message': key}})
        else:
            emit({'type': 'tool_call', 'toolCallId': 'tool', 'toolName': 'fixture', 'status': 'in_progress', 'rawInput': {'nested': [key]}})
            emit({'type': 'error', 'message': key})
            emit({'type': 'end', 'sessionId': 'fixture-session', 'stopReason': 'error'})
        """
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }
}

private final class ProviderKeyFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        XCTAssertEqual(request.httpMethod, "GET")
        let isGemini = request.url!.host == "generativelanguage.googleapis.com"
        let key = isGemini ? request.value(forHTTPHeaderField: "x-goog-api-key")
            : request.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "Bearer ", with: "")
        XCTAssertFalse(request.url!.absoluteString.contains(key ?? "fixture"))
        let accepted = key == "accepted-fixture" || key == "repeating-page-fixture"
        var body: [String: Any] = ["error": ["message": "provider-response-secret rejected-fixture"]]
        if accepted && isGemini {
            let isSecond = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.contains { $0.name == "pageToken" } == true
            body = ["models": isSecond
                ? [["name": "models/gemini-first", "supportedGenerationMethods": ["generateContent"]],
                   ["name": "models/gemini-second", "supportedGenerationMethods": ["generateContent"]]]
                : [["name": "models/gemini-first", "supportedGenerationMethods": ["generateContent"]],
                   ["name": "models/embedding-only", "supportedGenerationMethods": ["embedContent"]]]]
            if !isSecond || key == "repeating-page-fixture" { body["nextPageToken"] = "second" }
        } else if accepted {
            XCTAssertEqual(request.url!.host, "api.x.ai")
            XCTAssertTrue(["/v1/models", "/v1/language-models"].contains(request.url!.path))
            body = ["models": [["id": "grok-first", "name": "Grok fixture"], ["id": "grok-first"], ["id": ""]]]
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: accepted ? 200 : 401, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: body))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
