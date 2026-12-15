import AppKit
import XCTest
@testable import ThoughtStream

@MainActor
final class ProviderSignInTests: XCTestCase {
    func testEachSignInButtonStartsItsProviderFlow() async throws {
        var submissions: [AccountProvider] = []
        let controls = ProviderAccountControls.all { provider, key, _ in
            XCTAssertNil(key)
            submissions.append(provider)
            return "Signed in"
        }
        XCTAssertEqual(controls.filter { $0.provider.supportsLocalSignIn }.map { $0.connectLocal.title }, [
            "Sign In with ChatGPT", "Sign In with Claude", "Sign In with Google", "Sign In with Grok"
        ])
        for control in controls where control.provider.supportsLocalSignIn {
            control.connectLocal.performClick(nil)
            for _ in 0..<50 where !control.connectKey.isEnabled { await Task.yield() }
            XCTAssertEqual(submissions.last, control.provider)
            XCTAssertEqual(control.status.stringValue, "Signed in")
        }
    }

    func testCancelReenablesKeyEntryAfterOpeningSignIn() async throws {
        let controls = ProviderAccountControls.all { _, _, _ in
            try await Task.sleep(for: .seconds(30))
            return "Unexpected success"
        }
        let google = try XCTUnwrap(controls.first { $0.provider == .gemini })
        google.connectLocal.performClick(nil)
        XCTAssertEqual(google.connectLocal.title, "Cancel Sign-in")
        google.connectLocal.performClick(nil)
        for _ in 0..<50 where !google.connectKey.isEnabled { await Task.yield() }
        XCTAssertEqual(google.status.stringValue, "Connection cancelled.")
        XCTAssertTrue(google.keyField.isEnabled)
        XCTAssertEqual(google.connectLocal.title, "Sign In with Google")
    }

    func testReauthenticationWaitsForActiveChatsEvenWithNoKey() async throws {
        for provider in [AccountProvider.gemini, .grok] {
            let previousKey = provider.currentKey
            defer { provider.currentKey = previousKey }
            provider.currentKey = nil
            let directory = try temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let chat = Session(project: directory, thread: "existing", storageRoot: directory, provider: provider.agent)
            defer { chat.stop() }
            chat.turn = "active"
            do {
                _ = try await provider.connect(apiKey: nil, executable: directory, sessions: { [chat] },
                    configureQueue: { _ in XCTFail("Touched active chat") }, status: { _ in },
                    signIn: { _, _, _ in XCTFail("Opened login during an active turn") })
                XCTFail("Expected an active-chat error")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("Finish the active"))
            }
            XCTAssertEqual(chat.turn, "active")
        }
    }

    func testFailedOrCancelledLoginPreservesPriorCredentials() async throws {
        for provider in [AccountProvider.gemini, .grok] {
            let originalKey = provider.currentKey
            defer { provider.currentKey = originalKey }
            provider.currentKey = "previous-fixture"
            for reason: Error in [CancellationError(), CodexConnection.error("Fixture OAuth refusal")] {
                do {
                    _ = try await provider.connect(apiKey: nil, executable: URL(fileURLWithPath: "/unused"),
                        sessions: { [] }, configureQueue: { _ in XCTFail() }, status: { _ in },
                        signIn: { _, _, _ in throw reason })
                    XCTFail("Expected failure")
                } catch {
                    XCTAssertEqual(error.localizedDescription, reason.localizedDescription)
                }
                XCTAssertEqual(provider.currentKey, "previous-fixture")
            }
        }
    }

    func testExplicitGrokLoginIgnoresInheritedKeysAndRetainsTheAccountDirectory() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("grok")
        let originalKey = GrokConnection.sessionAPIKey, originalLogin = AccountProvider.grok.prefersSignIn
        defer {
            GrokConnection.sessionAPIKey = originalKey
            AccountProvider.grok.prefersSignIn = originalLogin
        }
        GrokConnection.sessionAPIKey = "old-fixture"
        AccountProvider.grok.prefersSignIn = false
        let inherited = ["XAI_API_KEY": "ambient-1", "GROK_CODE_XAI_API_KEY": "ambient-2", "GROK_HOME": "/account"]
        let before = GrokConnection.subprocessEnvironment(from: inherited, executable: executable,
                                                          signIn: AccountProvider.grok.prefersSignIn)
        XCTAssertEqual(before["XAI_API_KEY"], "ambient-1")
        _ = try await AccountProvider.grok.connect(apiKey: nil, executable: executable, sessions: { [] },
                                                   configureQueue: { _ in }, status: { _ in }, signIn: { _, _, _ in })
        XCTAssertNil(GrokConnection.sessionAPIKey)
        XCTAssertTrue(AccountProvider.grok.prefersSignIn)
        let after = GrokConnection.subprocessEnvironment(from: inherited, executable: executable,
                                                         signIn: AccountProvider.grok.prefersSignIn)
        XCTAssertNil(after["XAI_API_KEY"])
        XCTAssertNil(after["GROK_CODE_XAI_API_KEY"])
        XCTAssertEqual(after["GROK_HOME"], "/account")
    }

    func testGrokTerminalLoginUsesQuotedExecutableAndChecksExitStatus() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cli = directory.appendingPathComponent("agent with a ' quote")
        let scriptURL = directory.appendingPathComponent("Sign In.command")
        for exitCode in [0, 2] {
            let fixture = """
            #!/bin/zsh
            [[ "$GROK_TELEMETRY_ENABLED" == 0 && "$GROK_EXTERNAL_OTEL" == 0 ]] || exit 3
            printf '%s\\n' "$@" > received
            exit \(exitCode)
            """
            try writeExecutable(fixture, to: cli)
            try writeExecutable(ProviderSignIn.grokLoginScript(executable: cli,
                                                             directory: directory, environment: [:]), to: scriptURL)
            let driver = Process()
            driver.executableURL = URL(fileURLWithPath: "/usr/bin/script")
            driver.arguments = ["-q", "/dev/null", "/bin/zsh", scriptURL.path]
            driver.standardInput = FileHandle.nullDevice
            driver.standardOutput = FileHandle.nullDevice
            driver.standardError = FileHandle.nullDevice
            try driver.run()
            driver.waitUntilExit()
            let received = try String(contentsOf: directory.appendingPathComponent("received"), encoding: .utf8)
            XCTAssertEqual(received.split(separator: "\n").map(String.init), ["login"])
            if exitCode == 0 {
                try await ProviderSignIn.waitForLogin(in: directory)
            } else {
                do {
                    try await ProviderSignIn.waitForLogin(in: directory)
                    XCTFail("A failed login must not connect the account")
                } catch {
                    XCTAssertTrue(error.localizedDescription.contains("did not complete"))
                }
            }
            try FileManager.default.removeItem(at: directory.appendingPathComponent("result"))
        }
    }

    func testBothGoogleCLIsAuthenticateThroughACPWithoutStartingAChat() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        for (cliName, accepted) in [("agy", true), ("gemini", true), ("agy", false), ("gemini", false)] {
            let executable = directory.appendingPathComponent(cliName)
            let script = """
            #!/usr/bin/python3
            import json, sys
            if sys.argv[0].endswith('/agy'):
                assert sys.argv[1] == '--settings'
                assert json.loads(sys.argv[2]) == {'modelProvider':''}
                assert sys.argv[3:] == ['acp', '--disable-telemetry']
            else:
                assert sys.argv[1:] == ['--acp']
            def read(method):
                request = json.loads(sys.stdin.readline())
                assert request['method'] == method
                return request
            def reply(identifier, **response):
                print(json.dumps(dict(jsonrpc='2.0', id=identifier, **response)), flush=True)
            hello = read('initialize')
            reply(hello['id'], result={'authMethods': [{'id':'oauth-personal'}]})
            auth = read('authenticate')
            assert auth['params'] == {'methodId':'oauth-personal'}
            reply(auth['id'], \(accepted ? "result=None" : "error={'code':-32000,'message':'fixture refusal'}"))
            """
            try writeExecutable(script, to: executable)
            if accepted {
                try await ProviderSignIn.signInWithGoogle(executable: executable, directory: directory)
            } else {
                do {
                    try await ProviderSignIn.signInWithGoogle(executable: executable, directory: directory)
                    XCTFail("An ACP authentication error must reach the caller")
                } catch {
                    XCTAssertTrue(error.localizedDescription.contains("could not complete"))
                }
            }
        }
    }

    func testCancellingPendingGoogleLoginStopsTheCLI() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("agy")
        let script = """
        #!/usr/bin/python3
        import sys, json, time
        json.loads(sys.stdin.readline())
        print(json.dumps({'jsonrpc':'2.0','id':1,'result':{'authMethods':[{'id':'oauth-personal'}]}}), flush=True)
        assert json.loads(sys.stdin.readline())['method'] == 'authenticate'
        open('waiting', 'w').close()
        time.sleep(30)
        """
        try writeExecutable(script, to: executable)
        let task = Task { try await ProviderSignIn.signInWithGoogle(executable: executable, directory: directory) }
        let waiting = directory.appendingPathComponent("waiting")
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: waiting.path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: waiting.path))
        task.cancel()
        do {
            try await task.value
            XCTFail("Cancelled OAuth must not connect the account")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("login-fixture-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    private func writeExecutable(_ script: String, to file: URL) throws {
        try script.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
    }
}
