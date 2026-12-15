import AppKit

@MainActor
final class CodexConnection {
    // API-key sessions use dedicated stdio processes; Codex itself stores no credential.
    static var sessionAPIKey: String?
    enum AccountType: String { case chatGPT = "chatgpt", apiKey }
    nonisolated static let execAPIKeyVariable = "CODEX_API_KEY"
    nonisolated static let apiKeyBaseURL = "https://api.openai.com/v1"
    // Explicit OpenAI credentials must not follow a provider or proxy left in
    // the user's CLI configuration. Local sign-in keeps that configuration.
    nonisolated static let apiKeyArguments = [
        "-c", "cli_auth_credentials_store=\"ephemeral\"",
        "-c", "model_provider=\"openai\"",
        "-c", "openai_base_url=\"https://api.openai.com/v1\""
    ]
    // Per-process overrides also cover users who enabled analytics or OTLP in
    // their CLI config. Do not change account, model, or update preferences.
    nonisolated static let privacyArguments = [
        "-c", "analytics.enabled=false",
        "-c", "feedback.enabled=false",
        "-c", "otel.exporter=\"none\"",
        "-c", "otel.trace_exporter=\"none\"",
        "-c", "otel.metrics_exporter=\"none\""
    ]

    nonisolated static func launchArguments(usingAPIKey: Bool, socket: URL? = nil) -> [String] {
        privacyArguments + (usingAPIKey ? apiKeyArguments : []) + ["app-server"]
            + (socket.map { ["--listen", "unix://" + $0.path] } ?? [])
    }
    private static let accountRead = "account/read"
    private static let accountLogin = "account/login/start"
    var onEvent: (([String: Any]) -> Void)?
    var onDisconnect: (() -> Void)?
    var onNetworkActivity: () -> Void = { ConnectivityMonitor.shared.recordNetworkActivity() }
    private var configuringAPIKey = false
    private var providerAPIKey: String?
    private var process: Process?
    private var persistentID: UUID?
    private var socket: LocalRuntimeSocket?
    private let input = Pipe(), output = Pipe(), errors = Pipe()
    private var buffer = Data()
    private var nextID = 1
    private var callbacks: [Int: (Result<[String: Any], Error>) -> Void] = [:]

    func start(executable: URL, project: URL? = nil, persistentID: UUID? = nil) async throws {
        guard process == nil, socket == nil else { return }
        let directory = try project ?? AgentInstructions.runtimeDirectory()
        if let key = Self.sessionAPIKey {
            try await startWithKey(key, executable: executable, directory: directory)
            return
        }
        if let persistentID {
            self.persistentID = persistentID
            let url = try await CodexRuntimeHost.ensure(executable: executable, project: directory, id: persistentID)
            let socket = LocalRuntimeSocket(); self.socket = socket
            socket.onMessage = { [weak self] data in var line = data; line.append(10); self?.receive(line) }
            socket.onDisconnect = { [weak self] in self?.socket = nil; self?.disconnected() }
            do { try await socket.open(url); try await initialize() }
            catch { socket.close(); self.socket = nil; throw error }
            return
        }
        try await startStdio(executable: executable, directory: directory, ephemeral: false)
    }

    func accountType() async throws -> AccountType? {
        let result = try await request(Self.accountRead, ["refreshToken": false])
        guard let type = (result["account"] as? [String: Any])?["type"] as? String else { return nil }
        return AccountType(rawValue: type)
    }

    private static let signInTimeout = Duration.seconds(300)
    private static let signInPollInterval = Duration.seconds(2)

    static func ensureLocalSignIn(executable: URL, status: (String) -> Void) async throws {
        // Explicitly use the default CLI credential store even if the app is
        // currently using an ephemeral API key.
        let probe = CodexConnection()
        defer { probe.stop() }
        try await probe.startStdio(executable: executable, directory: AgentInstructions.runtimeDirectory(), ephemeral: false)
        if try await probe.accountType() == .chatGPT { return }
        guard NSWorkspace.shared.open(try await probe.startChatGPTLogin()) else {
            throw error("Could not open the ChatGPT sign-in page.")
        }
        status("Finish signing in to ChatGPT in your browser.")
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: signInTimeout)
        while clock.now < deadline {
            try await Task.sleep(for: signInPollInterval)
            if try await probe.accountType() == .chatGPT { return }
        }
        throw error("ChatGPT sign-in timed out. Connect again to retry.")
    }

    private func startChatGPTLogin() async throws -> URL {
        let result = try await request(Self.accountLogin, ["type": AccountType.chatGPT.rawValue])
        guard let text = result["authUrl"] as? String, let url = Self.chatGPTLoginURL(text) else {
            throw Self.error("Codex did not provide a ChatGPT sign-in URL.")
        }
        return url
    }

    nonisolated static func chatGPTLoginURL(_ text: String) -> URL? {
        guard let url = URL(string: text), url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(), ["auth.openai.com", "chatgpt.com"].contains(host),
              url.user == nil, url.password == nil, url.port == nil || url.port == 443 else { return nil }
        return url
    }

    nonisolated static func environment(usingAPIKey: Bool, inheriting base: [String: String]) -> [String: String] {
        var environment = base
        environment.removeValue(forKey: "OPENAI_API_KEY")
        environment.removeValue(forKey: execAPIKeyVariable)
        if usingAPIKey {
            environment["OPENAI_BASE_URL"] = apiKeyBaseURL
            environment.removeValue(forKey: "OPENAI_ORGANIZATION")
            environment.removeValue(forKey: "OPENAI_PROJECT")
        }
        return environment
    }

    func startWithKey(_ key: String, executable: URL, directory: URL) async throws {
        configuringAPIKey = true
        defer { configuringAPIKey = false }
        try await startStdio(executable: executable, directory: directory, ephemeral: true)
        do {
            let response = try await request(Self.accountLogin, ["type": AccountType.apiKey.rawValue, "apiKey": key])
            guard response["type"] as? String == AccountType.apiKey.rawValue, try await accountType() == .apiKey else {
                throw Self.error("Codex did not accept API-key mode.")
            }
        } catch {
            stop()
            throw Self.error("Codex could not configure the OpenAI API key.")
        }
    }

    /// Amazon's supported Codex configuration uses a separate, durable home so
    /// its threads and credentials never share the user's OpenAI configuration.
    func startErgo(executable: URL, directory: URL, apiKey: String? = nil, runtimeRoot: URL? = nil) async throws {
        guard process == nil, socket == nil else { return }
        let key = try ErgoConnection.requireAPIKey(apiKey ?? ErgoConnection.sessionAPIKey)
        let root = try ErgoConnection.prepareRuntime(at: runtimeRoot)
        providerAPIKey = key
        do {
            // Initializing in the private home avoids loading project startup
            // integrations with the credential. Thread requests supply the
            // real project cwd after the pinned connection is verified.
            try await startStdio(executable: executable, directory: root, ephemeral: true,
                                 arguments: ErgoConnection.launchArguments,
                                 environment: ErgoConnection.environment(key: key, runtimeRoot: root,
                                                                          inheriting: ProcessInfo.processInfo.environment))
            let response = try await request("config/read")
            try ErgoConnection.validateConfiguration(response["config"] as? [String: Any] ?? [:])
        } catch {
            stop()
            throw error
        }
    }

    private func startStdio(executable: URL, directory: URL, ephemeral: Bool,
                            arguments: [String]? = nil, environment: [String: String]? = nil) async throws {
        let task = Process()
        task.executableURL = executable
        task.currentDirectoryURL = directory
        task.arguments = arguments ?? Self.launchArguments(usingAPIKey: ephemeral)
        task.standardInput = input; task.standardOutput = output; task.standardError = errors
        task.environment = environment ?? Self.environment(usingAPIKey: ephemeral, inheriting: ProcessInfo.processInfo.environment)
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            Task { @MainActor [weak self] in self?.receive(data) }
        }
        errors.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, !ephemeral else { return }
            Task { @MainActor [weak self] in self?.onEvent?(["method": "runtime/stderr", "params": ["text": String(decoding: data, as: UTF8.self)]]) }
        }
        task.terminationHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.process = nil
                self.disconnected()
            }
        }
        try task.run(); process = task
        do { try await initialize() }
        catch { stop(); throw error }
    }

    private func initialize() async throws {
        _ = try await request("initialize", ["clientInfo": ["name": "thoughtstream_native", "title": "ThoughtStream", "version": "0.1.0"], "capabilities": ["experimentalApi": true]])
        try send(["method": "initialized", "params": [:]])
    }

    private func disconnected() {
        let pending = callbacks; callbacks.removeAll()
        for callback in pending.values { callback(.failure(Self.error("Codex disconnected."))) }
        onDisconnect?()
    }

    func request(_ method: String, _ params: [String: Any] = [:]) async throws -> [String: Any] {
        let id = nextID; nextID += 1
        return try await withCheckedThrowingContinuation { continuation in
            callbacks[id] = { result in
                continuation.resume(with: result.mapError { error in
                    let response = error as NSError
                    guard response.domain == "ThoughtStream.CodexResponse" else { return error }
                    var info = response.userInfo; info["CodexRequestMethod"] = method
                    return NSError(domain: response.domain, code: response.code, userInfo: info)
                })
            }
            do { try send(["id": id, "method": method, "params": params]) }
            catch { callbacks.removeValue(forKey: id); continuation.resume(throwing: error) }
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 120_000_000_000)
                if let callback = self?.callbacks.removeValue(forKey: id) { callback(.failure(Self.error("\(method) timed out. The requested action may still be running."))) }
            }
        }
    }

    func listModels() async throws -> [[String: Any]] {
        var result: [[String: Any]] = []
        var cursor: String?
        var seenCursors = Set<String>()
        repeat {
            var parameters: [String: Any] = [:]
            if let cursor { parameters["cursor"] = cursor }
            let page = try await request("model/list", parameters)
            result += page["data"] as? [[String: Any]] ?? []
            let next = page["nextCursor"] as? String
            if let next, !seenCursors.insert(next).inserted {
                throw Self.error("The model list returned a repeated page. Try refreshing again.")
            }
            cursor = next
            try Task.checkCancellation()
        } while cursor != nil
        return result
    }

    func respond(_ id: Any, result: [String: Any]) throws { try send(["id": id, "result": result]) }
    func stop(terminateRuntime: Bool = false) {
        socket?.close(); socket = nil
        buffer = Data()
        output.fileHandleForReading.readabilityHandler = nil; errors.fileHandleForReading.readabilityHandler = nil
        try? input.fileHandleForWriting.close()
        if let process, process.isRunning { process.terminate() }
        process = nil
        if terminateRuntime, let persistentID { CodexRuntimeHost.stop(id: persistentID) }
        let pending = callbacks; callbacks.removeAll()
        for callback in pending.values { callback(.failure(CancellationError())) }
    }
    private func send(_ message: [String: Any]) throws {
        var bytes = try JSONSerialization.data(withJSONObject: message)
        if let socket { try socket.send(bytes) }
        else {
            guard process?.isRunning == true else { throw Self.error("Codex is not running.") }
            bytes.append(10); try input.fileHandleForWriting.write(contentsOf: bytes)
        }
        guard !configuringAPIKey else { return }
        var event = ProviderAPIKeyHTTP.redacting(message, key: providerAPIKey) as? [String: Any] ?? [:]
        event["_direction"] = "outgoing"; onEvent?(event)
    }
    private func receive(_ data: Data) {
        for line in Self.completeLines(appending: data, to: &buffer) {
            guard let rawMessage = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  let message = ProviderAPIKeyHTTP.redacting(rawMessage, key: providerAPIKey) as? [String: Any] else { continue }
            if ProviderNetworkActivity.codex(message) { onNetworkActivity() }
            if let id = message["id"] as? Int, message["method"] == nil, let callback = callbacks.removeValue(forKey: id) {
                if let error = message["error"] as? [String: Any] {
                    callback(.failure(NSError(domain: "ThoughtStream.CodexResponse", code: error["code"] as? Int ?? -1,
                                              userInfo: [NSLocalizedDescriptionKey: error["message"] as? String ?? "Codex request failed."])))
                }
                else { callback(.success(message["result"] as? [String: Any] ?? [:])) }
            }
            guard !configuringAPIKey else { continue }
            var event = message; event["_direction"] = "incoming"; onEvent?(event)
        }
    }
    /// Appends a chunk and returns its complete lines. Earlier bytes never
    /// contain a newline, so only the new chunk is scanned, and the buffer is
    /// trimmed once rather than once per line.
    static func completeLines(appending chunk: Data, to buffer: inout Data) -> [Data] {
        buffer.append(chunk)
        guard let newline = chunk.lastIndex(of: 10) else { return [] }
        let end = buffer.endIndex - (chunk.endIndex - newline)
        let lines = buffer[..<end].split(separator: 10).map { Data($0) }
        let remainder = buffer[(end + 1)...]
        buffer = remainder.isEmpty ? Data() : remainder.withUnsafeBytes { Data($0) }
        return lines
    }
    static func error(_ message: String) -> NSError { NSError(domain: "ThoughtStream", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
}
