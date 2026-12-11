import XCTest
import Darwin
@testable import ThoughtStream

final class ClaudeAPIKeyTests: XCTestCase {
    @MainActor
    func testModelsCheckAcceptsValidKeyAndRejectsUnauthorizedKey() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ModelsFixture.self]
        try await ClaudeConnection.checkAPIKey("accepted-fixture", configuration: configuration)
        do {
            try await ClaudeConnection.checkAPIKey("rejected-fixture", configuration: configuration)
            XCTFail("An unauthorized key should fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("rejected"))
            XCTAssertFalse(error.localizedDescription.contains("rejected-fixture"))
        }
    }

    @MainActor
    func testCancellingStalledClaudeAccountCheckReapsTheProcess() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("claude")
        let pidFile = root.appendingPathComponent("pid")
        let script = """
        #!/bin/sh
        echo $$ > "$(dirname "$0")/pid"
        exec /bin/sleep 10
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let check = Task { try await ClaudeConnection.hasLocalSignIn(executable: executable) }
        defer { check.cancel() }
        for _ in 0..<200 {
            if (try? String(contentsOf: pidFile))?.isEmpty == false { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let pid = try XCTUnwrap(Int32(try String(contentsOf: pidFile).trimmingCharacters(in: .whitespacesAndNewlines)))
        check.cancel()
        do {
            _ = try await check.value
            XCTFail("The cancelled check should throw")
        } catch is CancellationError {}
        let alive = kill(pid, 0), processError = errno
        XCTAssertEqual(alive, -1)
        XCTAssertEqual(processError, ESRCH)
    }

    func testExplicitKeyUsesAnthropicAndClearsCompetingCredentials() {
        let base = ["ANTHROPIC_BASE_URL": "https://gateway.invalid", "ANTHROPIC_AUTH_TOKEN": "gateway",
                    "CLAUDE_CODE_OAUTH_TOKEN": "login", "CLAUDE_CODE_USE_VERTEX": "1", "CLAUDECODE": "1", "PATH": "/bin"]
        let env = ClaudeConnection.environment(for: "test-only", inheriting: base)
        XCTAssertEqual(env, ["ANTHROPIC_BASE_URL": "https://api.anthropic.com", "ANTHROPIC_API_KEY": "test-only", "PATH": "/bin"]
            .merging(ClaudeConnection.privacyEnvironment) { _, optOut in optOut })
    }

    func testLocalModePreservesExistingClaudeConfiguration() {
        let base = ["ANTHROPIC_BASE_URL": "https://gateway.invalid", "CLAUDE_CONFIG_DIR": "/custom", "CLAUDECODE": "1"]
        let env = ClaudeConnection.environment(for: nil, inheriting: base)
        XCTAssertEqual(env, ["ANTHROPIC_BASE_URL": "https://gateway.invalid", "CLAUDE_CONFIG_DIR": "/custom"]
            .merging(ClaudeConnection.privacyEnvironment) { _, optOut in optOut })
    }
}

private final class ModelsFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        XCTAssertEqual(request.url?.absoluteString, "https://api.anthropic.com/v1/models?limit=1")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")
        let status = request.value(forHTTPHeaderField: "x-api-key") == "accepted-fixture" ? 200 : 401
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
