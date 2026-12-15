import AppKit

/// Login commands run in their own empty directory, with the provider taking
/// care of browser callbacks, credentials and account storage.
@MainActor
enum ProviderSignIn {
    static func run(_ provider: AccountProvider, _ executable: URL, _ status: (String) -> Void) async throws {
        switch provider {
        case .codex: return try await CodexConnection.ensureLocalSignIn(executable: executable, status: status)
        case .claude: return try await ClaudeConnection.ensureLocalSignIn(executable: executable, status: status)
        case .gemini, .grok: break
        case .ergo, .openrouter: throw CodexConnection.error("Use this provider’s API-key or browser connection.")
        }
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("thoughtstream-login-" + UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: directory) }
        try Task.checkCancellation()
        if provider == .gemini {
            status("Finish signing in to Google in your browser.")
            try await signInWithGoogle(executable: executable, directory: directory)
            return
        }
        let file = directory.appendingPathComponent("Sign In.command")
        let script = grokLoginScript(executable: executable, directory: directory)
        try script.write(to: file, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        status("Finish signing in in Terminal and your browser.")
        let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        _ = try await NSWorkspace.shared.open([file], withApplicationAt: terminal, configuration: .init())
        try await waitForLogin(in: directory)
    }

    /// The command returns only after the provider finishes login. The only
    /// value passed back to the app is its exit status. Removing the directory
    /// on cancellation or timeout tells the script to stop its child.
    static func grokLoginScript(executable: URL, directory: URL,
                                environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        // Preserve an explicitly configured account directory across the switch to Terminal.
        let privacy = GrokConnection.telemetryVariables.map { "export " + $0 + "=0" }.joined(separator: "\n")
        let config = environment["GROK_HOME"].map { "export GROK_HOME=" + quote($0) } ?? ""
        return """
        #!/bin/zsh
        umask 077
        cd -- \(quote(directory.path)) || exit 1
        export PATH=\(quote(executable.deletingLastPathComponent().path)):"$PATH"
        unset XAI_API_KEY GROK_CODE_XAI_API_KEY
        \(privacy)
        \(config)
        \(quote(executable.path)) login < /dev/tty &
        login_pid=$!
        (
            while [[ -e 'Sign In.command' ]]; do /bin/sleep 1; done
            kill -TERM "$login_pid" 2>/dev/null
        ) &
        watcher_pid=$!
        cleanup() {
            local login_status=$?
            kill "$watcher_pid" 2>/dev/null
            if [[ -e 'Sign In.command' ]]; then
                print -r -- "$login_status" > result.tmp && /bin/mv result.tmp result
            fi
        }
        trap cleanup EXIT
        trap 'kill -TERM "$login_pid" 2>/dev/null; exit 1' HUP INT TERM
        wait "$login_pid"
        exit $?
        """
    }

    static func waitForLogin(in directory: URL) async throws {
        let result = directory.appendingPathComponent("result")
        let clock = ContinuousClock(), deadline = clock.now + .seconds(300)
        while clock.now < deadline {
            try Task.checkCancellation()
            if let status = try? String(contentsOf: result, encoding: .utf8) {
                guard status.trimmingCharacters(in: .whitespacesAndNewlines) == "0" else {
                    throw CodexConnection.error("Sign-in did not complete. Check the provider’s message in Terminal and try again.")
                }
                return
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw CodexConnection.error("Sign-in timed out. Click Sign In to try again.")
    }

    /// Antigravity and the legacy Gemini CLI both implement Google OAuth over ACP.
    /// Wait for its authenticate response without creating a chat or submitting a prompt.
    static func signInWithGoogle(executable: URL, directory: URL) async throws {
        let task = Process(), input = Pipe(), output = Pipe()
        task.executableURL = executable
        task.arguments = GeminiConnection.isAntigravity(executable)
            ? ["--settings", #"{"modelProvider":""}"#, "acp", "--disable-telemetry"] : ["--acp"]
        task.currentDirectoryURL = directory
        task.environment = GeminiConnection.subprocessEnvironment(from: ProcessInfo.processInfo.environment,
                                                                  executable: executable, googleSignIn: true)
        task.standardInput = input
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        let writer = input.fileHandleForWriting, reader = output.fileHandleForReading
        func stop() {
            try? writer.close()
            guard task.isRunning else { return }
            task.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                if task.isRunning { kill(task.processIdentifier, SIGKILL) }
            }
        }
        func send(id: Int, method: String, params: [String: Any]) throws {
            let request: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
            try writer.write(contentsOf: try JSONSerialization.data(withJSONObject: request) + Data([10]))
        }

        try Task.checkCancellation()
        try task.run()
        var timedOut = false
        let timer = Task {
            try await Task.sleep(for: .seconds(300))
            timedOut = true
            stop()
        }
        defer {
            timer.cancel()
            stop()
            try? reader.close()
        }
        try await withTaskCancellationHandler {
            try send(id: 1, method: "initialize", params: ["protocolVersion": 1, "clientCapabilities": [:]])
            var expectedID = 1
            for try await line in reader.bytes.lines {
                try Task.checkCancellation()
                guard let response = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                      let id = response["id"] as? Int, id == expectedID else { continue }
                guard response["error"] == nil, response["result"] != nil else {
                    throw CodexConnection.error("Gemini CLI could not complete Google sign-in. Check your browser and try again.")
                }
                if id == 2 { return }
                let result = response["result"] as? [String: Any]
                let methods = result?["authMethods"] as? [[String: Any]]
                guard methods?.contains(where: { $0["id"] as? String == "oauth-personal" }) == true else {
                    throw CodexConnection.error("This Gemini CLI does not offer Google sign-in. Update the CLI and try again.")
                }
                expectedID = 2
                try send(id: 2, method: "authenticate", params: ["methodId": "oauth-personal"])
            }
            try Task.checkCancellation()
            throw CodexConnection.error(timedOut ? "Google sign-in timed out. Click Sign In to try again."
                : "Gemini CLI ended before confirming Google sign-in. Click Sign In to try again.")
        } onCancel: {
            Task { @MainActor in stop() }
        }
    }
}
