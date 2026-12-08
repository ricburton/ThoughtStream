import XCTest
@testable import ThoughtStream

final class ProviderTelemetryTests: XCTestCase {
    func testClaudeOverridesTelemetryWithoutDisablingUpdatesOrChangingAccount() {
        let inherited = ["DISABLE_TELEMETRY": "0", "DISABLE_ERROR_REPORTING": "0",
                         "CLAUDE_CODE_ENABLE_TELEMETRY": "1", "DISABLE_FEEDBACK_COMMAND": "0",
                         "CLAUDE_CONFIG_DIR": "/custom/account", "ANTHROPIC_AUTH_TOKEN": "fixture",
                         "DISABLE_AUTOUPDATER": "0", "ANTHROPIC_MODEL": "selected-model"]
        let environment = ClaudeConnection.environment(for: nil, inheriting: inherited)
        XCTAssertEqual(environment["DISABLE_TELEMETRY"], "1")
        XCTAssertEqual(environment["DISABLE_ERROR_REPORTING"], "1")
        XCTAssertEqual(environment["DISABLE_FEEDBACK_COMMAND"], "1")
        XCTAssertEqual(environment["CLAUDE_CODE_ENABLE_TELEMETRY"], "0")
        for key in ["CLAUDE_CONFIG_DIR", "ANTHROPIC_AUTH_TOKEN", "DISABLE_AUTOUPDATER", "ANTHROPIC_MODEL"] {
            XCTAssertEqual(environment[key], inherited[key])
        }
        XCTAssertNil(environment["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"])
    }

    @MainActor
    func testClaudeLoginScriptAppliesOptOutsToActualSubprocess() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("privacy-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("fake claude's runtime")
        let fixture = #"""
        #!/usr/bin/python3
        import json, os, sys
        assert sys.argv[1:] == ["auth", "login", "--claudeai"]
        names = ["DISABLE_TELEMETRY", "DISABLE_ERROR_REPORTING", "DISABLE_FEEDBACK_COMMAND", "CLAUDE_CODE_ENABLE_TELEMETRY", "CLAUDE_CONFIG_DIR"]
        print(json.dumps({key: os.environ.get(key) for key in names}))
        """#
        try fixture.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let script = root.appendingPathComponent("login.command")
        try ClaudeConnection.signInScript(executable: executable, configDirectory: "/account's folder")
            .write(to: script, atomically: true, encoding: .utf8)
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = [script.path]
        process.environment = ["PATH": "/usr/bin:/bin", "CLAUDE_CODE_ENABLE_TELEMETRY": "1", "DISABLE_TELEMETRY": "0"]
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let actual = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
        XCTAssertEqual(actual, ["DISABLE_TELEMETRY": "1", "DISABLE_ERROR_REPORTING": "1",
                                "DISABLE_FEEDBACK_COMMAND": "1", "CLAUDE_CODE_ENABLE_TELEMETRY": "0",
                                "CLAUDE_CONFIG_DIR": "/account's folder"])
    }

    func testGrokOverridesEveryTelemetryChannelAndPreservesFunctionalSettings() {
        let inherited = ["GROK_TELEMETRY_ENABLED": "1", "GROK_EXTERNAL_OTEL": "1",
                         "GROK_TELEMETRY_TRACE_UPLOAD": "1", "GROK_TELEMETRY_MIXPANEL_ENABLED": "1",
                         "GROK_FEEDBACK_ENABLED": "1", "XAI_API_KEY": "fixture",
                         "GROK_MODEL": "selected-model", "PATH": "/custom/bin", "GROK_AUTO_UPDATE": "true"]
        let environment = GrokConnection.subprocessEnvironment(from: inherited, executable: URL(fileURLWithPath: "/custom/grok"))
        for key in ["GROK_TELEMETRY_ENABLED", "GROK_EXTERNAL_OTEL", "GROK_TELEMETRY_TRACE_UPLOAD",
                    "GROK_TELEMETRY_MIXPANEL_ENABLED", "GROK_FEEDBACK_ENABLED"] {
            XCTAssertEqual(environment[key], "0")
        }
        for key in ["XAI_API_KEY", "GROK_MODEL", "GROK_AUTO_UPDATE"] {
            XCTAssertEqual(environment[key], inherited[key])
        }
        XCTAssertTrue(environment["PATH"]?.hasSuffix("/custom/bin") == true)
    }

    func testPersistentCodexUsesTheSameOptOutsAndPreservesSocketAddress() {
        let socket = URL(fileURLWithPath: "/tmp/example.sock")
        let arguments = CodexConnection.launchArguments(usingAPIKey: false, socket: socket)
        XCTAssertEqual(Array(arguments.suffix(3)), ["app-server", "--listen", "unix:///tmp/example.sock"])
        for setting in ["analytics.enabled=false", "feedback.enabled=false", "otel.exporter=\"none\"",
                        "otel.trace_exporter=\"none\"", "otel.metrics_exporter=\"none\""] {
            XCTAssertTrue(arguments.contains(setting))
        }
        XCTAssertFalse(arguments.contains(where: { $0.contains("update") || $0.contains("model") }))
    }
}
