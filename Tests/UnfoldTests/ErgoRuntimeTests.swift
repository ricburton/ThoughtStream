import Foundation
import XCTest
@testable import ThoughtStream

@MainActor
final class ErgoRuntimeTests: XCTestCase {
    func testDedicatedRuntimeDropsAmbientAccountsAndKeepsTokenOutOfArguments() {
        let environment = ErgoConnection.environment(key: "ergo-secret", runtimeRoot: URL(fileURLWithPath: "/private/ergo"),
            inheriting: ["PATH": "/bin", "HOME": "/home/user", "AWS_ACCESS_KEY_ID": "old", "AWS_REGION": "wrong",
                         "OPENAI_API_KEY": "openai", "OPENAI_BASE_URL": "https://wrong.invalid", "CODEX_SQLITE_HOME": "/other"])
        XCTAssertEqual(environment, ["PATH": "/bin", "HOME": "/home/user", "CODEX_HOME": "/private/ergo",
                                     "AWS_REGION": "us-west-2", "AWS_BEARER_TOKEN_BEDROCK": "ergo-secret"])
        XCTAssertFalse(ErgoConnection.launchArguments.joined().contains("ergo-secret"))
    }

    func testMissingOrInvalidKeyDoesNotLaunch() async throws {
        let previous = ErgoConnection.sessionAPIKey
        defer { ErgoConnection.sessionAPIKey = previous }
        ErgoConnection.sessionAPIKey = nil
        let connection = CodexConnection()
        do {
            try await connection.startErgo(executable: URL(fileURLWithPath: "/must-not-run"), directory: URL(fileURLWithPath: "/tmp"))
            XCTFail("Missing credentials must fail before starting a process")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Settings")) }
        for key in ["", "contains space", "newline\n", "control\u{0}"] {
            XCTAssertThrowsError(try ErgoConnection.requireAPIKey(key))
        }
    }

    func testRuntimePinsAmazonAndRedactsCredentialsFromEventsAndErrors() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ErgoRuntimeTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("codex")
        let script = #"""
        #!/usr/bin/python3
        import json, os, sys
        key = os.environ['AWS_BEARER_TOKEN_BEDROCK']
        assert key not in str(sys.argv)
        assert os.environ['AWS_REGION'] == 'us-west-2'
        assert os.environ['CODEX_HOME'].endswith('/runtime')
        assert 'OPENAI_API_KEY' not in os.environ
        options = {}
        for index, arg in enumerate(sys.argv[1:-1], 1):
            if arg == '-c':
                name, value = sys.argv[index + 1].split('=', 1)
                options[name] = value
        assert options['model_reasoning_effort'] == '"max"'
        assert options['web_search'] == '"disabled"'
        assert 'AWS_BEARER_TOKEN_BEDROCK' in options['shell_environment_policy.exclude']
        for line in sys.stdin:
            request = json.loads(line)
            if 'id' not in request: continue
            method = request['method']
            if method == 'initialize': result = {}
            elif method == 'config/read':
                result = {'config': {
                    'model_provider': 'thoughtstream-ergo', 'web_search': 'disabled',
                    'shell_environment_policy': {'exclude': ['AWS_BEARER_TOKEN_BEDROCK']},
                    'model_providers': {'thoughtstream-ergo': {
                        'base_url': 'https://bedrock-runtime.us-west-2.amazonaws.com/openai/v1',
                        'env_key': 'AWS_BEARER_TOKEN_BEDROCK', 'wire_api': 'responses', 'requires_openai_auth': False}}}}
            elif method == 'fixture/error':
                print(json.dumps({'id': request['id'], 'error': {'code': -1, 'message': key}}), flush=True)
                continue
            else: raise AssertionError(method)
            print(json.dumps({'id': request['id'], 'result': result}), flush=True)
            print(json.dumps({'method': 'runtime/stderr', 'params': {'text': key}}), flush=True)
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let connection = CodexConnection()
        defer { connection.stop() }
        connection.onNetworkActivity = {}
        var events: [[String: Any]] = []
        connection.onEvent = { events.append($0) }
        try await connection.startErgo(executable: executable, directory: root, apiKey: "secret-fixture",
                                       runtimeRoot: root.appendingPathComponent("runtime"))
        do {
            _ = try await connection.request("fixture/error")
            XCTFail("Expected provider error")
        } catch { XCTAssertEqual(error.localizedDescription, "[redacted]") }
        XCTAssertFalse(String(describing: events).contains("secret-fixture"))
        XCTAssertTrue(String(describing: events).contains("[redacted]"))
        let attributes = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("runtime").path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    }

    func testRuntimeRejectsUnexpectedCredentialRoutes() throws {
        var provider: [String: Any] = ["base_url": ErgoConnection.baseURL, "env_key": ErgoConnection.tokenVariable,
                                       "wire_api": "responses", "requires_openai_auth": false]
        func config() -> [String: Any] {
            ["model_provider": ErgoConnection.providerID, "web_search": "disabled",
             "shell_environment_policy": ["exclude": [ErgoConnection.tokenVariable]],
             "model_providers": [ErgoConnection.providerID: provider]]
        }
        XCTAssertNoThrow(try ErgoConnection.validateConfiguration(config()))
        provider["base_url"] = "https://wrong.invalid/v1"
        XCTAssertThrowsError(try ErgoConnection.validateConfiguration(config()))
        provider["base_url"] = ErgoConnection.baseURL
        provider["env_http_headers"] = ["Authorization": "OTHER_TOKEN"]
        XCTAssertThrowsError(try ErgoConnection.validateConfiguration(config()))
    }

    func testKeyCheckRequiresCompletedInferenceAndSanitizesFailures() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ErgoKeyFixture.self]
        try await ErgoConnection.checkAPIKey("accepted-fixture", configuration: configuration)
        for key in ["rejected-fixture", "quota-fixture", "incomplete-fixture", "empty-fixture"] {
            do {
                try await ErgoConnection.checkAPIKey(key, configuration: configuration)
                XCTFail("Expected failed access check for \(key)")
            } catch {
                XCTAssertFalse(error.localizedDescription.contains(key))
                XCTAssertFalse(error.localizedDescription.contains("provider-secret"))
            }
        }
    }
}

private final class ErgoKeyFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        XCTAssertEqual(request.url?.absoluteString, "https://bedrock-runtime.us-west-2.amazonaws.com/openai/v1/responses")
        XCTAssertEqual(request.httpMethod, "POST")
        let key = request.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "Bearer ", with: "")
        var body: [String: Any] = ["status": "completed", "output": [["type": "message", "content": [["type": "output_text", "text": "OK"]]]]]
        var status = 200
        if key == "rejected-fixture" { status = 403; body = ["error": ["message": "provider-secret rejected-fixture"]] }
        if key == "quota-fixture" { status = 429 }
        if key == "incomplete-fixture" { body["status"] = "incomplete" }
        if key == "empty-fixture" { body["output"] = [] }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: body))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
