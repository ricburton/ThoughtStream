import Foundation
import Darwin

/// Headless Grok CLI. Each turn starts `grok` with streaming JSON and resumes
/// the same session id. Discovery uses `grok models` and never sends a prompt.
@MainActor
final class GrokConnection {
    var onEvent: (([String: Any]) -> Void)?
    var onSession: ((String) -> Void)?
    private var process: Process?
    private var generation: UUID?
    private var buffer = Data()
    private var turnID: String?
    private var messageID = UUID().uuidString
    private var thoughtID = UUID().uuidString
    private var text = ""
    private var thought = ""
    private var failure: String?
    private var interrupted = false
    private var sawEnd = false
    private var stopReason: String?
    private var tools: [String: [String: Any]] = [:]
    private var activeAPIKey: String?
    private var activeAPIRuntime: APIKeyRuntime?
    private var preparation: ProviderMetadataCommand?
    private let apiRuntimeRoot: URL

    init(apiRuntimeRoot: URL? = nil) {
        self.apiRuntimeRoot = apiRuntimeRoot ?? Self.apiRuntimeDirectory
    }

    /// Prompt JSON above this stays off the command line. macOS ARG_MAX is 1 MiB.
    static let promptJSONLimit = 700_000
    private static let successReasons: Set<String> = ["end_turn", "max_tokens"]

    static func executable() throws -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let directories = [home + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
            + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let override = UserDefaults.standard.string(forKey: "grokPath")
        let paths = [override].compactMap { $0 } + directories.map { $0 + "/grok" }
        guard let path = paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw CodexConnection.error("Install Grok CLI, then open Settings → Accounts → Grok to sign in or connect an xAI API key.")
        }
        return URL(fileURLWithPath: path)
    }

    static func arguments(model: String, effort: String, mode: AccessMode, resume: String?, promptJSON: String?, attachmentDirectory: URL?) -> [String] {
        var args = ["--output-format", "streaming-json", "--model", model, "--effort", effort,
                    "--permission-mode", mode == .fullAccess ? "bypassPermissions" : "default",
                    "--no-memory", "--no-auto-update"]
        if let resume {
            args += ["--resume", resume]
        } else if let attachmentDirectory {
            args += ["--add-dir", attachmentDirectory.path]
        }
        if let promptJSON {
            args += ["--prompt-json", promptJSON]
        } else {
            args += ["--verbatim", "-p"]
        }
        return args
    }

    // The official CLI toggles product metrics, traces, external OTLP and feedback independently.
    nonisolated static let telemetryVariables = ["GROK_TELEMETRY_ENABLED", "GROK_TELEMETRY_TRACE_UPLOAD",
                                                 "GROK_TELEMETRY_MIXPANEL_ENABLED", "GROK_EXTERNAL_OTEL", "GROK_FEEDBACK_ENABLED"]

    nonisolated static func subprocessEnvironment(from base: [String: String], executable: URL,
                                                 signIn: Bool = false) -> [String: String] {
        var environment = base
        if signIn {
            environment.removeValue(forKey: apiKeyVariable)
            environment.removeValue(forKey: "GROK_CODE_XAI_API_KEY")
        }
        environment["PATH"] = [executable.deletingLastPathComponent().path, "/opt/homebrew/bin", "/usr/local/bin", environment["PATH"] ?? "/usr/bin:/bin"].joined(separator: ":")
        environment["NO_COLOR"] = "1"
        for variable in telemetryVariables { environment[variable] = "0" }
        return environment
    }

    /// Image blocks use the ACP prompt shape. Nil means the caller should send text instead.
    static func promptJSON(prompt: String, attachments: [ChatAttachment]) throws -> String? {
        guard !attachments.isEmpty else { return nil }
        var blocks: [[String: Any]] = []
        if !prompt.isEmpty { blocks.append(["type": "text", "text": prompt]) }
        for attachment in attachments {
            let data = try Data(contentsOf: URL(fileURLWithPath: attachment.path))
            blocks.append(["type": "image", "data": data.base64EncodedString(), "mimeType": "image/png"])
        }
        let encoded = try JSONSerialization.data(withJSONObject: ["type": "acp", "content": blocks])
        guard encoded.count <= promptJSONLimit else { return nil }
        return String(decoding: encoded, as: UTF8.self)
    }

    /// `grok models` prints a marker line per model. The default is marked with `*`.
    static func parseModels(_ listing: String) -> [[String: Any]] {
        let efforts = InferenceSettings.grokEfforts.map { ["reasoningEffort": $0] }
        var records: [[String: Any]] = []
        var seen = Set<String>()
        for line in listing.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let marker = trimmed.first, ["*", "-", "+"].contains(marker) else { continue }
            var id = String(trimmed.dropFirst().trimmingCharacters(in: .whitespaces))
            if let note = id.range(of: " (") { id = String(id[..<note.lowerBound]) }
            let model = id
            guard !model.isEmpty, !model.contains(where: \.isWhitespace), seen.insert(model).inserted else { continue }
            let name = InferenceSettings.grokModels.first { $0.id == model }?.name ?? model
            records.append(["model": model, "displayName": name,
                            "supportedReasoningEfforts": efforts, "defaultReasoningEffort": "xhigh"])
        }
        return records
    }

    static func listModels(executable: URL) async throws -> [[String: Any]] {
        if let key = sessionAPIKey { return try await models(apiKey: key) }
        let environment = subprocessEnvironment(from: ProcessInfo.processInfo.environment, executable: executable,
                                                signIn: AccountProvider.grok.prefersSignIn)
        let output = try await ProviderMetadataCommand(timeout: 30).run(executable: executable, arguments: ["models"],
            environment: environment, operation: "Grok model lookup")
        guard output.status == 0 else { throw CodexConnection.error("Grok could not list models. Check your account in Settings and try again.") }
        let records = parseModels(String(decoding: output.data, as: UTF8.self))
        guard !records.isEmpty else { throw CodexConnection.error("Grok returned no models. Your saved models are still available.") }
        return records
    }

    func send(_ prompt: String, attachments: [ChatAttachment], executable: URL, project: URL,
              model: String, effort: String, resume: String?, beforeLaunch: () throws -> Void = {}) async throws {
        guard process == nil, preparation == nil else { throw CodexConnection.error("Wait for Grok to finish, or stop the current turn.") }
        let apiKey = Self.sessionAPIKey
        let apiRuntime: APIKeyRuntime?
        if apiKey != nil {
            apiRuntime = try Self.apiRuntime(resume: resume, root: apiRuntimeRoot)
        } else {
            guard resume?.hasPrefix(Self.apiSessionPrefix) != true else {
                throw CodexConnection.error("This Grok chat uses an API key. Reconnect an API key to resume it, or start a new chat with your existing sign-in.")
            }
            apiRuntime = nil
        }
        let resume = apiRuntime?.resume ?? resume
        _ = try Session.messageInput(prompt, attachments: attachments)
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("thoughtstream-grok-" + UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var launched = false
        defer { if !launched { try? fm.removeItem(at: directory) } }
        let encoded = try Self.promptJSON(prompt: prompt, attachments: attachments)
        var stdinText = prompt
        var attachmentDirectory: URL?
        if !attachments.isEmpty && encoded == nil {
            // A resumed session already has the folders from its first turn, and
            // the CLI refuses --add-dir together with --resume. Oversized images
            // then live inside the project so the agent can still read them.
            let folder = resume == nil
                ? directory.appendingPathComponent("attachments")
                : project.appendingPathComponent(".thoughtstream-grok-attachments")
            if resume == nil { attachmentDirectory = folder }
            let note = try Self.stage(attachments, in: folder)
            stdinText = prompt.isEmpty ? note : prompt + "\n\n" + note
        }
        let inputURL = directory.appendingPathComponent("input.txt")
        let errorURL = directory.appendingPathComponent("stderr.txt")
        try Data((encoded == nil ? stdinText : "").utf8).write(to: inputURL)
        fm.createFile(atPath: errorURL.path, contents: nil)
        let stdin = try FileHandle(forReadingFrom: inputURL)
        let stderr = try FileHandle(forWritingTo: errorURL)
        defer { if !launched { try? stdin.close(); try? stderr.close() } }
        let task = Process(), stdout = Pipe()
        task.executableURL = executable
        task.currentDirectoryURL = project
        task.arguments = Self.arguments(model: model, effort: effort, mode: AccessMode.selected, resume: resume,
                                        promptJSON: encoded, attachmentDirectory: attachmentDirectory)
        var env = Self.subprocessEnvironment(from: ProcessInfo.processInfo.environment, executable: executable,
                                             signIn: apiKey == nil && AccountProvider.grok.prefersSignIn)
        env = Self.environment(for: apiKey, runtimeDirectory: apiRuntime?.directory, inheriting: env)
        if let apiRuntime {
            try Self.prepareAPIKeyRuntime(apiRuntime, model: model)
            let inspection = ProviderMetadataCommand()
            preparation = inspection
            defer { if preparation === inspection { preparation = nil } }
            try await Self.validateAPIKeyConfiguration(executable: executable, project: project, runtime: apiRuntime,
                                                      environment: env, inspection: inspection)
            try Task.checkCancellation()
            guard preparation === inspection else { throw CancellationError() }
        }
        task.environment = env
        task.standardInput = stdin
        task.standardOutput = stdout
        task.standardError = apiKey == nil ? stderr : FileHandle.nullDevice
        try Task.checkCancellation()
        try beforeLaunch()
        try task.run()
        activeAPIKey = apiKey; activeAPIRuntime = apiRuntime
        launched = true
        process = task
        let token = UUID(); generation = token
        buffer.removeAll(); text = ""; thought = ""; failure = nil; interrupted = false; sawEnd = false; stopReason = nil; tools.removeAll()
        messageID = UUID().uuidString; thoughtID = UUID().uuidString; turnID = UUID().uuidString
        emit("turn/started", ["turn": ["id": turnID!]])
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

    private static func stage(_ attachments: [ChatAttachment], in directory: URL) throws -> String {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return try attachments.enumerated().map { index, attachment in
            let image = directory.appendingPathComponent("image-\(index).png")
            if fm.fileExists(atPath: image.path) { try fm.removeItem(at: image) }
            try fm.copyItem(at: URL(fileURLWithPath: attachment.path), to: image)
            return "Attached image: \(image.path)"
        }.joined(separator: "\n")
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
        onEvent?(["_provider": "grok", "payload": event])
        switch event["type"] as? String {
        case "thought":
            guard let data = event["data"] as? String, !data.isEmpty else { return }
            ConnectivityMonitor.shared.recordNetworkActivity()
            thought += data
            emit("item/reasoning/summaryTextDelta", ["itemId": thoughtID, "delta": data])
        case "text":
            finishThought()
            guard let data = event["data"] as? String, !data.isEmpty else { return }
            ConnectivityMonitor.shared.recordNetworkActivity()
            text += data
            emit("item/agentMessage/delta", ["itemId": messageID, "delta": data])
        case "tool_call":
            finishThought()
            finishMessage(final: false)
            let id = event["toolCallId"] as? String ?? UUID().uuidString
            let item: [String: Any] = ["id": id, "type": "dynamicToolCall",
                                       "tool": event["toolName"] ?? event["title"] ?? "Grok tool",
                                       "arguments": event["rawInput"] ?? [:], "status": "inProgress"]
            tools[id] = item
            emit("item/started", ["item": item])
        case "tool_call_update":
            let id = event["toolCallId"] as? String ?? ""
            var item = tools[id] ?? ["id": id, "type": "dynamicToolCall", "tool": "Grok tool"]
            let status = event["status"] as? String ?? ""
            let done = ["completed", "failed", "cancelled"].contains(status)
            item["status"] = status == "completed" ? "completed" : done ? "failed" : "inProgress"
            if event["rawOutput"] != nil { item["output"] = Self.display(event["rawOutput"]!) }
            if done { tools.removeValue(forKey: id) } else { tools[id] = item }
            emit(done ? "item/completed" : "item/started", ["item": item])
        case "end":
            sawEnd = true
            stopReason = event["stopReason"] as? String
            if let id = event["sessionId"] as? String, !id.isEmpty { onSession?(activeAPIRuntime?.sessionID(id) ?? id) }
            if let error = event["error"] as? String, !error.isEmpty { failure = error }
        case "error":
            if let id = event["sessionId"] as? String, !id.isEmpty { onSession?(activeAPIRuntime?.sessionID(id) ?? id) }
            failure = event["message"] as? String ?? "Grok reported an error."
            if text.isEmpty, let partial = event["text"] as? String, !partial.isEmpty { text = partial }
        default:
            break
        }
    }

    private func finishThought() {
        guard !thought.isEmpty else { return }
        emit("item/completed", ["item": ["id": thoughtID, "type": "reasoning", "summary": [thought]]])
        thought = ""; thoughtID = UUID().uuidString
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
        let succeeded = status == 0 && sawEnd && failure == nil && !interrupted && Self.successReasons.contains(stopReason ?? "")
        finishThought()
        finishMessage(final: succeeded)
        var turn: [String: Any] = ["id": turnID ?? "", "status": interrupted ? "interrupted" : succeeded ? "completed" : "failed"]
        if !succeeded && !interrupted {
            let reason = stopReason.map { "Grok stopped (\($0))." }
            let detail = failure ?? reason ?? (stderr.isEmpty ? "Grok exited without a successful result (status \(status))." : stderr)
            let guidance = activeAPIKey == nil
                ? "\nSign in under Settings → Accounts → Grok and check that your account can use this model."
                : "\nCheck the Grok API key in Settings and the model's availability to that key."
            turn["error"] = ["message": detail + guidance]
        }
        turnID = nil
        emit("turn/completed", ["turn": turn])
        activeAPIKey = nil; activeAPIRuntime = nil
    }

    func interrupt() {
        interrupted = true
        preparation?.cancel()
        terminateProcess()
    }
    func stop() {
        preparation?.cancel(); preparation = nil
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
        onEvent?(["method": method, "params": ProviderAPIKeyHTTP.redacting(params, key: activeAPIKey), "_provider": "grok"])
    }
    private static func display(_ value: Any) -> String {
        if let text = value as? String { return text }
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]) else {
            return String(describing: value)
        }
        return String(decoding: data, as: UTF8.self)
    }
}
