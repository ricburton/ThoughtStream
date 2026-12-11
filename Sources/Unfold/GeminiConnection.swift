import Foundation
import Darwin

/// Google's documented headless JSONL protocols. Each turn starts a process
/// and resumes the exact provider session; no prompt is sent during discovery.
@MainActor
final class GeminiConnection {
    var onEvent: (([String: Any]) -> Void)?
    var onSession: ((String) -> Void)?
    private var process: Process?
    private var generation: UUID?
    private var buffer = Data()
    private var turnID: String?
    private var messageID = UUID().uuidString
    private var text = ""
    private var result: [String: Any]?
    private var failure: String?
    private var interrupted = false
    private var tools: [String: [String: Any]] = [:]
    private var antigravity = false
    private var responseStep: Int?
    private var activeAPIKey: String?
    private var activeAPIRuntime: APIKeyRuntime?
    private let apiRuntimeRoot: URL

    init(apiRuntimeRoot: URL? = nil) {
        self.apiRuntimeRoot = apiRuntimeRoot ?? Self.apiRuntimeDirectory
    }

    nonisolated static func isAntigravity(_ executable: URL) -> Bool {
        ["agy", "antigravity"].contains(executable.deletingPathExtension().lastPathComponent)
    }

    static func executable(antigravity: Bool? = nil) throws -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let names = antigravity.map { $0 ? ["agy"] : ["gemini"] } ?? ["agy", "gemini"]
        let directories = [home + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
            + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let override = UserDefaults.standard.string(forKey: "geminiPath").flatMap { path -> String? in
            guard let antigravity else { return path }
            return isAntigravity(URL(fileURLWithPath: path)) == antigravity ? path : nil
        }
        let paths = [override].compactMap { $0 } + names.flatMap { name in directories.map { $0 + "/" + name } }
        guard let path = paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            if antigravity == false, sessionAPIKey != nil {
                throw CodexConnection.error("This API-key conversation was started with the legacy Gemini CLI. Install ‘gemini’ to resume it, or use Antigravity for a new chat.")
            }
            throw CodexConnection.error(antigravity == false
                ? "This conversation belongs to the legacy Gemini CLI. Install and sign in to ‘gemini’ to resume it, or start a new Gemini chat with Antigravity."
                : "Install Google's Antigravity CLI, then connect Gemini in Settings → Accounts using Google sign-in or an API key.")
        }
        return URL(fileURLWithPath: path)
    }

    private static func usesAntigravity(session: String) -> Bool {
        session.hasPrefix("agy:") || session.hasPrefix(antigravityAPISessionPrefix)
    }

    static func executable(forSession session: String?) throws -> URL {
        try executable(antigravity: session.map { usesAntigravity(session: $0) })
    }

    static func arguments(model: String, mode: AccessMode, resume: String?, antigravity: Bool = false,
                          modelProvider: String? = nil) -> [String] {
        if antigravity {
            var settings = ["agentMode": "", "toolPermission": "request-review"]
            settings["modelProvider"] = modelProvider
            let json = String(decoding: try! JSONEncoder().encode(settings), as: UTF8.self)
            var args = ["--input-format", "stream-json", "--output-format", "stream-json", "--model", model,
                        "--settings", json]
            if mode == .fullAccess { args.append("--dangerously-skip-permissions") }
            if let resume { args += ["--conversation", resume] }
            return args
        }
        // Headless CLI cannot display permission prompts. In default mode it
        // denies actions needing approval; only explicit Full access uses yolo.
        var args = ["--output-format", "stream-json", "--model", model,
                    "--approval-mode", mode == .fullAccess ? "yolo" : "default"]
        if let resume { args += ["--resume", resume] }
        return args
    }

    nonisolated static func stripNestedSessionEnvironment(from environment: inout [String: String]) {
        for key in Array(environment.keys) where key == "GEMINI_CLI" || key.hasPrefix("GEMINI_CLI_") {
            environment.removeValue(forKey: key)
        }
    }

    nonisolated static func subprocessEnvironment(from base: [String: String], executable: URL,
                                                 googleSignIn: Bool = false) -> [String: String] {
        var env = base
        stripNestedSessionEnvironment(from: &env)
        env["PATH"] = [executable.deletingLastPathComponent().path, "/opt/homebrew/bin", "/usr/local/bin", env["PATH"] ?? "/usr/bin:/bin"].joined(separator: ":")
        env["NO_COLOR"] = "1"
        if googleSignIn {
            for variable in ["GEMINI_API_KEY", "GOOGLE_API_KEY", "GOOGLE_GEMINI_BASE_URL", "AGY_ADC_AUTH"] {
                env.removeValue(forKey: variable)
            }
            if !isAntigravity(executable) { env["GEMINI_CLI_AUTH_OVERRIDE"] = "oauth-personal" }
        }
        if !isAntigravity(executable) {
            // Gemini CLI's documented process-scoped OpenTelemetry controls.
            // Usage statistics are a separate settings.json preference; agy's
            // telemetry preference is account-scoped, not a CLI setting.
            env["GEMINI_TELEMETRY_ENABLED"] = "false"
            env["GEMINI_TELEMETRY_TRACES_ENABLED"] = "false"
            env["GEMINI_TELEMETRY_LOG_PROMPTS"] = "false"
        }
        return env
    }

    func send(_ prompt: String, attachments: [ChatAttachment], executable: URL, project: URL,
              model: String, resume: String?, beforeLaunch: () throws -> Void = {}) throws {
        guard process == nil else { throw CodexConnection.error("Wait for Gemini to finish, or stop the current turn.") }
        // Persist the runtime in the opaque session ID so legacy conversations
        // never get resumed against a different provider's session store.
        var executable = executable
        var resume = resume
        let apiKey = Self.sessionAPIKey
        if let id = resume {
            guard id.hasPrefix(Self.apiSessionPrefix) == (apiKey != nil) else {
                throw CodexConnection.error(apiKey == nil
                    ? "This Gemini chat uses an API key. Reconnect an API key to resume it, or start a new chat with your Google sign-in."
                    : "This Gemini chat uses your existing sign-in. Reconnect that sign-in to resume it, or start a new API-key chat.")
            }
            let requiresAntigravity = Self.usesAntigravity(session: id)
            if Self.isAntigravity(executable) != requiresAntigravity {
                executable = try Self.executable(antigravity: requiresAntigravity)
            }
        }
        let usesAntigravity = Self.isAntigravity(executable)
        let apiRuntime: APIKeyRuntime?
        if apiKey != nil {
            apiRuntime = try Self.apiRuntime(resume: resume, root: apiRuntimeRoot, antigravity: usesAntigravity)
            resume = apiRuntime?.resume
        } else {
            apiRuntime = nil
            if usesAntigravity, let id = resume { resume = String(id.dropFirst("agy:".count)) }
        }
        let runtimeModel = apiKey != nil ? try Self.apiModel(model, antigravity: usesAntigravity) : model
        let googleSignIn = apiKey == nil && AccountProvider.gemini.prefersSignIn
        _ = try Session.messageInput(prompt, attachments: attachments)
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("thoughtstream-gemini-" + UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var launched = false
        defer { if !launched { try? fm.removeItem(at: directory) } }
        // Stage images under simple names, so CLI @path parsing is unambiguous.
        // The directory is included explicitly because attachments live outside
        // the project. No unrelated directories are added to Gemini's workspace.
        var input = prompt
        for (index, attachment) in attachments.enumerated() {
            let image = directory.appendingPathComponent("image-\(index).png")
            try fm.copyItem(at: URL(fileURLWithPath: attachment.path), to: image)
            input += "\n@\"\(image.path)\""
        }
        let inputURL = directory.appendingPathComponent("input.txt")
        let errorURL = directory.appendingPathComponent("stderr.txt")
        let inputData = usesAntigravity
            ? try JSONSerialization.data(withJSONObject: ["event": "user", "message": ["content": input]]) + Data([10])
            : Data(input.utf8)
        try inputData.write(to: inputURL)
        fm.createFile(atPath: errorURL.path, contents: nil)
        let stdin = try FileHandle(forReadingFrom: inputURL)
        let stderr = try FileHandle(forWritingTo: errorURL)
        defer { if !launched { try? stdin.close(); try? stderr.close() } }
        let task = Process(), stdout = Pipe()
        task.executableURL = executable; task.currentDirectoryURL = project
        task.arguments = Self.arguments(model: runtimeModel, mode: AccessMode.selected, resume: resume,
                                        antigravity: usesAntigravity, modelProvider: apiKey != nil ? "gemini" : googleSignIn ? "" : nil)
        if !attachments.isEmpty { task.arguments! += [usesAntigravity ? "--add-dir" : "--include-directories", directory.path] }
        let inheritedEnvironment = ProcessInfo.processInfo.environment
        var environment = Self.subprocessEnvironment(from: inheritedEnvironment, executable: executable, googleSignIn: googleSignIn)
        environment = Self.environment(for: apiKey, runtimeDirectory: apiRuntime?.directory, antigravity: usesAntigravity, inheriting: environment)
        if let apiRuntime, usesAntigravity {
            try fm.createDirectory(at: apiRuntime.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } else if let apiRuntime {
            try Self.prepareAPIKeyRuntime(apiRuntime, project: project, systemSettings: Self.systemSettingsURL(in: inheritedEnvironment))
            for name in ["GEMINI_CLI_SYSTEM_SETTINGS_PATH", "GEMINI_CLI_SYSTEM_DEFAULTS_PATH"] {
                environment[name] = inheritedEnvironment[name]
            }
        }
        task.environment = environment
        task.standardInput = stdin; task.standardOutput = stdout
        task.standardError = apiKey == nil ? stderr : FileHandle.nullDevice
        try beforeLaunch()
        try task.run()
        activeAPIKey = apiKey; activeAPIRuntime = apiRuntime
        launched = true
        process = task
        antigravity = usesAntigravity; responseStep = nil
        let token = UUID(); generation = token
        buffer.removeAll(); text = ""; result = nil; failure = nil; interrupted = false; tools.removeAll()
        messageID = UUID().uuidString; turnID = UUID().uuidString
        emit("turn/started", ["turn": ["id": turnID!]])
        // One reader delivers frames in order and drains EOF before completion.
        // stderr goes to a file so neither pipe can deadlock the other.
        Task.detached { [weak self] in
            defer {
                try? stdin.close(); try? stderr.close(); try? stdout.fileHandleForReading.close()
                try? fm.removeItem(at: directory)
            }
            while true {
                let bytes = stdout.fileHandleForReading.availableData
                if bytes.isEmpty { break }
                await self?.receive(bytes, generation: token)
            }
            task.waitUntilExit()
            var errorText = ""
            if let handle = try? FileHandle(forReadingFrom: errorURL) {
                if let end = try? handle.seekToEnd() {
                    try? handle.seek(toOffset: end > 8000 ? end - 8000 : 0)
                    if let bytes = try? handle.readToEnd() { errorText = String(decoding: bytes, as: UTF8.self) }
                }
                try? handle.close()
            }
            await self?.exited(status: task.terminationStatus, stderr: errorText, generation: token)
        }
    }

    private func receive(_ bytes: Data, generation token: UUID) {
        guard generation == token else { return }
        for line in CodexConnection.completeLines(appending: bytes, to: &buffer) {
            guard let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            receive(event)
        }
    }

    private func receive(_ rawEvent: [String: Any]) {
        let event = ProviderAPIKeyHTTP.redacting(rawEvent, key: activeAPIKey) as! [String: Any]
        onEvent?(["_provider": "gemini", "payload": event])
        if antigravity { receiveAntigravity(event); return }
        switch event["type"] as? String {
        case "init":
            if let id = event["session_id"] as? String, !id.isEmpty { onSession?(activeAPIRuntime?.sessionID(id) ?? id) }
        case "message":
            guard event["role"] as? String == "assistant", let content = event["content"] as? String else { return }
            ConnectivityMonitor.shared.recordNetworkActivity()
            if event["delta"] as? Bool == true {
                text += content
                emit("item/agentMessage/delta", ["itemId": messageID, "delta": content])
            } else {
                text = content
                emit("item/completed", ["item": ["id": messageID, "type": "agentMessage", "text": text, "phase": "commentary"]])
            }
        case "tool_use":
            finishMessage(final: false)
            let id = event["tool_id"] as? String ?? UUID().uuidString
            let item: [String: Any] = ["id": id, "type": "dynamicToolCall", "tool": event["tool_name"] ?? "Gemini tool",
                                       "arguments": event["parameters"] ?? [:], "status": "inProgress"]
            tools[id] = item; emit("item/started", ["item": item])
        case "tool_result":
            let id = event["tool_id"] as? String ?? ""
            var item = tools.removeValue(forKey: id) ?? ["id": id, "type": "dynamicToolCall"]
            item["status"] = event["status"] as? String == "success" ? "completed" : "failed"
            item["output"] = event["output"]; item["error"] = event["error"]
            emit("item/completed", ["item": item])
        case "error":
            let message = event["message"] as? String ?? "Gemini reported an error."
            if event["severity"] as? String == "warning" { emit("runtime/stderr", ["text": message]) }
            else { failure = message }
        case "result": result = event
        default: break
        }
    }

    private func receiveAntigravity(_ event: [String: Any]) {
        switch event["event"] as? String {
        case "init":
            if let id = event["conversation_id"] as? String, !id.isEmpty { onSession?(activeAPIRuntime?.sessionID(id) ?? "agy:" + id) }
        case "step_update":
            guard let step = event["step_update"] as? [String: Any] else { return }
            if step["step_type"] as? String == "agent_response" {
                let index = step["step_index"] as? Int
                if responseStep != index { finishMessage(final: false); responseStep = index }
                if let delta = step["text_delta"] as? String, !delta.isEmpty {
                    ConnectivityMonitor.shared.recordNetworkActivity()
                    text += delta
                    emit("item/agentMessage/delta", ["itemId": messageID, "delta": delta])
                }
            } else if step["step_type"] as? String == "tool", let index = step["step_index"] as? Int {
                finishMessage(final: false)
                let id = "agy-tool-\(index)"
                let info = step["tool_info"] as? [String: Any] ?? [:]
                var item = tools[id] ?? ["id": id, "type": "dynamicToolCall"]
                item["tool"] = step["tool_name"] ?? info["name"] ?? "Gemini tool"
                item["arguments"] = info["parameters"] ?? item["arguments"] ?? [:]
                let done = step["state"] as? String == "DONE"
                item["status"] = done ? (info["error"] == nil ? "completed" : "failed") : "inProgress"
                item["output"] = info["output"]; item["error"] = info["error"]
                if done { tools.removeValue(forKey: id) } else { tools[id] = item }
                emit(done ? "item/completed" : "item/started", ["item": item])
            }
        case "result":
            guard let envelope = event["result"] as? [String: Any] else { return }
            result = envelope
            if let id = envelope["conversation_id"] as? String, !id.isEmpty { onSession?(activeAPIRuntime?.sessionID(id) ?? "agy:" + id) }
            if let error = envelope["error"] as? String, !error.isEmpty { failure = error }
            // The terminal response is authoritative, including result-only replies.
            if let response = envelope["response"] as? String, !response.isEmpty { text = response }
        default: break
        }
    }

    private func finishMessage(final: Bool) {
        guard !text.isEmpty else { return }
        emit("item/completed", ["item": ["id": messageID, "type": "agentMessage", "text": text,
                                           "phase": final ? "final_answer" : "commentary"]])
        text = ""; messageID = UUID().uuidString
    }

    private func exited(status: Int32, stderr: String, generation token: UUID) {
        guard generation == token else { return }
        if !buffer.isEmpty, let event = try? JSONSerialization.jsonObject(with: buffer) as? [String: Any] { receive(event) }
        buffer.removeAll()
        process = nil; generation = nil
        let success = status == 0 && (result?["status"] as? String)?.lowercased() == "success" && failure == nil && !interrupted
        finishMessage(final: success)
        var turn: [String: Any] = ["id": turnID ?? "", "status": interrupted ? "interrupted" : success ? "completed" : "failed"]
        if !success && !interrupted {
            let resultError = result?["error"] as? [String: Any]
            let detail = failure ?? resultError?["message"] as? String ?? (stderr.isEmpty ? "Gemini exited without a successful result (status \(status))." : stderr)
            let guidance = activeAPIKey == nil
                ? "\nIf sign-in is required, choose Sign In with Google in Settings → Accounts → Gemini, then retry with a model available to that account."
                : "\nCheck the Gemini API key in Settings and the model's availability to that key."
            turn["error"] = ["message": detail + guidance]
        }
        turnID = nil
        emit("turn/completed", ["turn": turn])
        activeAPIKey = nil; activeAPIRuntime = nil
    }

    func interrupt() {
        interrupted = true
        terminateProcess()
    }
    func stop() {
        terminateProcess()
        generation = nil; process = nil; turnID = nil; activeAPIKey = nil; activeAPIRuntime = nil
    }
    private func terminateProcess() {
        guard let task = process, task.isRunning else { return }
        task.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            if task.isRunning { kill(task.processIdentifier, SIGKILL) }
        }
    }
    private func emit(_ method: String, _ params: [String: Any]) {
        onEvent?(["method": method, "params": ProviderAPIKeyHTTP.redacting(params, key: activeAPIKey), "_provider": "gemini"])
    }
}
