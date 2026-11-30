import XCTest
@testable import ThoughtStream

final class LocalEndpointAuthenticationTests: XCTestCase {
    private func network() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LocalRuntimeStub.self]
        return URLSession(configuration: configuration)
    }

    @MainActor
    func testCredentialsAreScopedToCompleteEndpointAndNeverSaved() throws {
        let suite = "endpoint-auth-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let credentials = LocalEndpointCredentials()
        let registry = LocalModelRegistry(defaults: defaults, credentials: credentials, discover: { [] })
        let first = try registry.addEndpoint("https://api.example.test/tenant-a/v1/", apiKey: "synthetic-first-token")
        let second = try registry.addEndpoint("https://api.example.test/tenant-b", apiKey: "synthetic-second-token")
        XCTAssertNotEqual(first.key, second.key)
        XCTAssertEqual(first.baseURL.absoluteString, "https://api.example.test/tenant-a")
        XCTAssertEqual(credentials.key(for: first), "synthetic-first-token")
        XCTAssertEqual(credentials.key(for: second), "synthetic-second-token")
        let saved = try JSONSerialization.data(withJSONObject: defaults.persistentDomain(forName: suite) ?? [:])
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("synthetic-"))
        let relaunched = LocalModelRegistry(defaults: defaults, credentials: LocalEndpointCredentials(), discover: { [] })
        XCTAssertFalse(relaunched.hasAPIKey(for: first))
        XCTAssertEqual(LocalRuntime.all(defaults: defaults).suffix(2), [first, second])
        try registry.setAPIKey(nil, for: first)
        XCTAssertFalse(registry.hasAPIKey(for: first))
        XCTAssertTrue(registry.hasAPIKey(for: second))
        registry.removeEndpoint(second)
        XCTAssertFalse(registry.hasAPIKey(for: second))
        XCTAssertFalse(LocalRuntime.all(defaults: defaults).contains(second))
    }

    func testAuthenticatedEndpointsRequireHTTPSExceptExactLoopback() throws {
        let credentials = LocalEndpointCredentials()
        for address in ["http://localhost:9000", "http://127.0.0.1:9000", "http://127.2.3.4:9000", "http://[::1]:9000", "https://api.example.test"] {
            let runtime = try XCTUnwrap(LocalRuntime.custom(address))
            XCTAssertNoThrow(try credentials.set("synthetic-token", for: runtime), address)
        }
        for address in ["http://api.example.test", "http://192.168.1.20:9000", "http://localhost.example.test", "http://127.0.0.1.example.test"] {
            let runtime = try XCTUnwrap(LocalRuntime.custom(address))
            XCTAssertThrowsError(try credentials.set("synthetic-token", for: runtime), address)
            XCTAssertNil(credentials.key(for: runtime))
            XCTAssertNoThrow(try credentials.set(nil, for: runtime))
        }
        XCTAssertThrowsError(try credentials.set("first\r\nAuthorization: other", for: LocalRuntime.custom("https://api.example.test")!))
        for address in ["https://user:secret@api.example.test", "https://api.example.test?api_key=secret", "https://api.example.test/#secret"] {
            XCTAssertNil(LocalRuntime.custom(address))
        }
        XCTAssertEqual(LocalRuntime.custom("HTTPS://API.EXAMPLE.TEST:443/v1/")?.baseURL,
                       LocalRuntime.custom("https://api.example.test")?.baseURL)
    }

    @MainActor
    func testConfiguredBuiltInAddressKeepsItsHistoricalModelIdentityAndNativeLoader() async throws {
        let suite = "endpoint-auth-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let registry = LocalModelRegistry(defaults: defaults, credentials: LocalEndpointCredentials(), discover: { [] })
        let custom = try registry.addEndpoint("http://127.0.0.1:1234/v1", apiKey: "synthetic-token")
        let matches = LocalRuntime.all(defaults: defaults).filter { $0.baseURL == custom.baseURL }
        XCTAssertEqual(matches, [custom])
        XCTAssertTrue(custom.isCustomEndpoint)
        XCTAssertEqual(custom.key, "lmstudio")
        let model = LocalModel(runtime: custom, name: "saved-model", loadMethod: .lmStudioAPI)
        let resolving = LocalModelRegistry(defaults: defaults, discover: {
            [LocalRuntimeStatus(runtime: custom, isRunning: true, models: [model], isInstalled: true)]
        }, load: { $0 })
        let resolved = try await resolving.resolve("lmstudio|saved-model")
        XCTAssertEqual(resolved, model)
        XCTAssertEqual(resolved.loadMethod, .lmStudioAPI)
        registry.removeEndpoint(custom)
        XCTAssertTrue(LocalRuntime.all(defaults: defaults).contains(.lmStudio))
    }

    @MainActor
    func testLegacyCustomModelResolvesOnlyAnUnambiguousEndpoint() async throws {
        let first = try XCTUnwrap(LocalRuntime.custom("https://api.example.test/first"))
        let second = try XCTUnwrap(LocalRuntime.custom("http://api.example.test"))
        let firstModel = LocalModel(runtime: first, name: "saved")
        let secondModel = LocalModel(runtime: second, name: "saved")
        let original = "custom:api.example.test|saved"
        XCTAssertTrue(first.matchesSavedModel(original))
        XCTAssertTrue(second.matchesSavedModel(original))
        let unique = LocalModelRegistry(discover: {
            [LocalRuntimeStatus(runtime: first, isRunning: true, models: [firstModel], isInstalled: true)]
        }, load: { $0 })
        let restored = try await unique.resolve(original)
        XCTAssertEqual(restored, firstModel)
        let ambiguous = LocalModelRegistry(discover: { [
            LocalRuntimeStatus(runtime: first, isRunning: true, models: [firstModel], isInstalled: true),
            LocalRuntimeStatus(runtime: second, isRunning: true, models: [secondModel], isInstalled: true)
        ] }, load: { $0 })
        do { _ = try await ambiguous.resolve(original); XCTFail("Do not choose an origin for an ambiguous saved address") }
        catch { XCTAssertTrue(error.localizedDescription.contains("more than one server")) }
        let selected = try await ambiguous.resolve(secondModel.identifier)
        XCTAssertEqual(selected, secondModel, "An explicit canonical choice always identifies its server")
    }

    @MainActor
    func testDiscoveryCompletionAndStreamingUseOnlyTheirEndpointCredential() async throws {
        defer { LocalRuntimeStub.reset() }
        let credentials = LocalEndpointCredentials()
        let first = try XCTUnwrap(LocalRuntime.custom("https://one.example.test"))
        let second = try XCTUnwrap(LocalRuntime.custom("https://two.example.test"))
        try credentials.set("synthetic-one", for: first)
        try credentials.set("synthetic-two", for: second)
        LocalRuntimeStub.respond = { request, body in
            let expected = request.url?.host == "one.example.test" ? "synthetic-one" : "synthetic-two"
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + expected)
            if request.url?.path == "/v1/models" { return (200, [Data(#"{"data":[{"id":"test-model"}]}"#.utf8)]) }
            if body["stream"] as? Bool == true {
                return (200, [Data("data: {\"choices\":[{\"delta\":{\"content\":\"streamed\"}}]}\ndata: [DONE]\n".utf8)])
            }
            return (200, [Data(#"{"choices":[{"message":{"content":"completed"}}]}"#.utf8)])
        }
        let network = network(); defer { network.invalidateAndCancel() }
        for runtime in [first, second] {
            let found = await LocalModelFinder.models(of: runtime, session: network, credentials: credentials)
            XCTAssertEqual(found?.map(\.name), ["test-model"])
            let client = LocalModelClient(runtime: runtime, session: network, credentials: credentials)
            let completed = try await client.complete(model: "test-model", messages: [.user("hello", images: [])])
            XCTAssertEqual(completed, "completed")
            let request = try client.chatRequest(model: "test-model", messages: [.user("hello", images: [])], tools: [], contextLength: nil)
            let reply = try await client.stream(request, onText: { _ in }, onReasoning: { _ in })
            XCTAssertEqual(reply.text, "streamed")
        }
    }

    @MainActor
    func testClientKeepsOneCredentialSnapshotAndUnauthenticatedFlowsStayUnchanged() throws {
        let credentials = LocalEndpointCredentials()
        let runtime = try XCTUnwrap(LocalRuntime.custom("https://api.example.test"))
        try credentials.set("synthetic-original", for: runtime)
        let client = LocalModelClient(runtime: runtime, session: .shared, credentials: credentials)
        try credentials.set("synthetic-replacement", for: runtime)
        func request(_ client: LocalModelClient) throws -> URLRequest {
            try client.chatRequest(model: "test", messages: [], tools: [], contextLength: nil)
        }
        XCTAssertEqual(try request(client).value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-original")
        XCTAssertEqual(try request(LocalModelClient(runtime: runtime, session: .shared, credentials: credentials)).value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-replacement")
        credentials.remove(runtime)
        XCTAssertNil(try request(LocalModelClient(runtime: runtime, session: .shared, credentials: credentials)).value(forHTTPHeaderField: "Authorization"))
        for runtime in LocalRuntime.builtIn {
            XCTAssertNil(try request(LocalModelClient(runtime: runtime, session: .shared, credentials: credentials)).value(forHTTPHeaderField: "Authorization"))
        }
    }

    func testRedirectsKeepAuthorizationOnlyWithinTheOriginalOrigin() throws {
        let policy = LocalEndpointRedirectPolicy(source: URL(string: "https://api.example.test/v1")!, apiKey: "synthetic-token")
        let same = try XCTUnwrap(policy.redirectedRequest(URLRequest(url: URL(string: "https://api.example.test:443/next")!)))
        XCTAssertEqual(same.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-token")
        for address in ["https://other.example.test/next", "http://api.example.test/next", "https://api.example.test:444/next", "https://user:secret@api.example.test/next"] {
            XCTAssertNil(policy.redirectedRequest(URLRequest(url: URL(string: address)!)), address)
        }
    }

    @MainActor
    func testDiscoveryAndChatBlockCrossOriginRedirectsOnTheWire() async throws {
        let fixture = Process(), output = Pipe()
        fixture.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        fixture.arguments = ["-u", "-c", Self.redirectServer]
        fixture.standardInput = FileHandle.nullDevice
        fixture.standardOutput = output; fixture.standardError = FileHandle.nullDevice
        try fixture.run()
        defer { fixture.terminate(); fixture.waitUntilExit() }
        let address = try XCTUnwrap(String(data: output.fileHandleForReading.availableData, encoding: .utf8))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let base = try XCTUnwrap(URL(string: address))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5; configuration.timeoutIntervalForResource = 15
        let network = URLSession(configuration: configuration); defer { network.invalidateAndCancel() }
        let credentials = LocalEndpointCredentials()
        for mode in ["same", "cross"] {
            let runtime = try XCTUnwrap(LocalRuntime.custom(base.appendingPathComponent(mode).absoluteString))
            try credentials.set("synthetic-wire-token", for: runtime)
            let models = await LocalModelFinder.models(of: runtime, session: network, credentials: credentials)
            XCTAssertEqual(models?.count, mode == "same" ? 1 : nil)
            let client = LocalModelClient(runtime: runtime, session: network, credentials: credentials)
            do {
                let answer = try await client.complete(model: "fixture", messages: [])
                XCTAssertEqual(mode, "same")
                XCTAssertEqual(answer, "complete")
            } catch { XCTAssertEqual(mode, "cross") }
            do {
                let reply = try await client.stream(client.chatRequest(model: "fixture", messages: [], tools: [], contextLength: nil),
                                                    onText: { _ in }, onReasoning: { _ in })
                XCTAssertEqual(mode, "same")
                XCTAssertEqual(reply.text, "stream")
            } catch { XCTAssertEqual(mode, "cross") }
        }
        let (data, _) = try await network.data(from: base.appendingPathComponent("stats"))
        let stats = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Int])
        XCTAssertEqual(stats["cross_requests"], 0, "The second origin must never receive a request or credential")
        XCTAssertEqual(stats["authorized_results"], 3, "Same-origin discovery and both chat paths retain the key")
    }

    @MainActor
    func testAuthenticatedHTTPAndStreamErrorsNeverExposeResponseBodies() async throws {
        defer { LocalRuntimeStub.reset() }
        let credentials = LocalEndpointCredentials()
        let runtime = try XCTUnwrap(LocalRuntime.custom("https://api.example.test"))
        try credentials.set("synthetic-secret", for: runtime)
        let network = network(); defer { network.invalidateAndCancel() }
        let client = LocalModelClient(runtime: runtime, session: network, credentials: credentials)
        LocalRuntimeStub.respond = { _, _ in (401, [Data(#"{"error":"rejected synthetic-secret plus sensitive-server-data"}"#.utf8)]) }
        do { _ = try await client.complete(model: "test", messages: []); XCTFail("Expected rejection") }
        catch {
            XCTAssertTrue(error.localizedDescription.contains("rejected the API key"))
            XCTAssertFalse(error.localizedDescription.contains("synthetic-secret"))
            XCTAssertFalse(error.localizedDescription.contains("sensitive-server-data"))
        }
        LocalRuntimeStub.respond = { _, _ in (200, [Data("data: {\"error\":\"synthetic-secret plus sensitive-server-data\"}\n".utf8)]) }
        do {
            _ = try await client.stream(client.chatRequest(model: "test", messages: [], tools: [], contextLength: nil), onText: { _ in }, onReasoning: { _ in })
            XCTFail("Expected stream error")
        } catch {
            XCTAssertFalse(error.localizedDescription.contains("synthetic-secret"))
            XCTAssertFalse(error.localizedDescription.contains("sensitive-server-data"))
        }
        LocalRuntimeStub.respond = { _, _ in (400, [Data(#"{"error":"tools not supported; rejected synthetic-secret"}"#.utf8)]) }
        do {
            _ = try await client.stream(client.chatRequest(model: "test", messages: [], tools: [], contextLength: nil), onText: { _ in }, onReasoning: { _ in })
            XCTFail("Expected tools refusal")
        } catch {
            XCTAssertTrue(LocalModelClient.isToolsRefusal(error))
            XCTAssertFalse(error.localizedDescription.contains("synthetic-secret"))
        }
    }

    @MainActor
    func testHostedServerIsNotAnAutomaticOfflineFallback() async throws {
        let suite = "endpoint-auth-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let remote = try XCTUnwrap(LocalRuntime.custom("https://api.example.test"))
        let hosted = LocalModel(runtime: remote, name: "hosted")
        let local = LocalModel(runtime: .ollama, name: "local")
        let registry = LocalModelRegistry(defaults: defaults, discover: { [
            LocalRuntimeStatus(runtime: remote, isRunning: true, models: [hosted], isInstalled: true),
            LocalRuntimeStatus(runtime: .ollama, isRunning: true, models: [local], isInstalled: true)
        ] }, canStart: { _ in false })
        await registry.refresh()
        XCTAssertEqual(registry.preferredModel(), hosted)
        XCTAssertEqual(registry.preferredModel(offlineOnly: true), local)
        let prompt = LocalModelConnection.systemPrompt(project: URL(fileURLWithPath: "/fixture"), tools: true, onThisMac: false)
        XCTAssertFalse(prompt.contains("No cloud service is involved"))
    }

    private static let redirectServer = #"""
import http.server, json, threading
counts = {'cross_requests': 0, 'authorized_results': 0}
class Target(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        counts['cross_requests'] += 1
        self.send_response(200); self.end_headers(); self.wfile.write(b'{}')
    do_POST = do_GET
    def log_message(self, *args): pass
target = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Target)
class Source(http.server.BaseHTTPRequestHandler):
    def handle_request(self):
        raw = self.rfile.read(int(self.headers.get('Content-Length', 0)))
        if self.path == '/stats':
            payload = json.dumps(counts).encode()
        elif self.path.startswith('/same/') or self.path.startswith('/cross/'):
            prefix = '' if self.path.startswith('/same/') else 'http://127.0.0.1:%d' % target.server_port
            self.send_response(307)
            self.send_header('Location', prefix + '/result/' + self.path.rsplit('/', 1)[-1])
            self.end_headers(); return
        else:
            if self.headers.get('Authorization') != 'Bearer synthetic-wire-token':
                self.send_response(401); self.end_headers(); return
            counts['authorized_results'] += 1
            if self.command == 'GET':
                payload = b'{"data":[{"id":"fixture"}]}'
            elif json.loads(raw).get('stream'):
                payload = b'data: {"choices":[{"delta":{"content":"stream"}}]}\ndata: [DONE]\n'
            else:
                payload = b'{"choices":[{"message":{"content":"complete"}}]}'
        self.send_response(200)
        self.send_header('Content-Length', str(len(payload)))
        self.end_headers(); self.wfile.write(payload)
    do_GET = handle_request
    do_POST = handle_request
    def log_message(self, *args): pass
source = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Source)
threading.Thread(target=target.serve_forever, daemon=True).start()
print('http://127.0.0.1:%d' % source.server_port, flush=True)
source.serve_forever()
"""#
}
