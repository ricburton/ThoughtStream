import Foundation
import Darwin

extension GrokConnection {
    static var sessionAPIKey: String?
    nonisolated static let apiKeyVariable = "XAI_API_KEY"
    nonisolated static let apiSessionPrefix = "grok-api:"
    static var apiRuntimeDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/UnfoldNative/GrokAPI", isDirectory: true)
    }

    // Official metadata endpoints: https://docs.x.ai/developers/rest-api-reference/inference/models
    static func checkAPIKey(_ key: String, configuration: URLSessionConfiguration = .ephemeral) async throws {
        _ = try await ProviderAPIKeyHTTP.json(url: URL(string: "https://api.x.ai/v1/models")!, key: key,
                                              header: "Authorization", bearer: true, provider: "Grok", configuration: configuration)
    }

    static func models(apiKey: String, configuration: URLSessionConfiguration = .ephemeral) async throws -> [[String: Any]] {
        let result = try await ProviderAPIKeyHTTP.json(url: URL(string: "https://api.x.ai/v1/language-models")!, key: apiKey,
                                                       header: "Authorization", bearer: true, provider: "Grok", configuration: configuration)
        guard let models = result["models"] as? [[String: Any]] else {
            throw CodexConnection.error("Grok returned an unreadable model list.")
        }
        var seen = Set<String>()
        return models.compactMap { model in
            guard let id = model["id"] as? String, !id.isEmpty, seen.insert(id).inserted else { return nil }
            return ["model": id, "displayName": model["name"] as? String ?? id,
                    "supportedReasoningEfforts": InferenceSettings.grokEfforts.map { ["reasoningEffort": $0] },
                    "defaultReasoningEffort": "xhigh"]
        }
    }

    struct APIKeyRuntime {
        let identifier: String
        let directory: URL
        let resume: String?
        func sessionID(_ id: String) -> String { GrokConnection.apiSessionPrefix + identifier + ":" + id }
    }

    static func apiRuntime(resume: String?, root: URL) throws -> APIKeyRuntime {
        var identifier = UUID().uuidString
        var providerID: String?
        if let resume {
            guard resume.hasPrefix(apiSessionPrefix) else {
                throw CodexConnection.error("This Grok chat uses your existing sign-in. Start a new chat to use an API key, or reconnect the existing sign-in to resume it.")
            }
            let parts = resume.dropFirst(apiSessionPrefix.count).split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, UUID(uuidString: String(parts[0])) != nil, !parts[1].isEmpty else {
                throw CodexConnection.error("This Grok API chat has an invalid session identifier.")
            }
            identifier = String(parts[0]); providerID = String(parts[1])
        }
        return APIKeyRuntime(identifier: identifier, directory: root.appendingPathComponent(identifier, isDirectory: true), resume: providerID)
    }

    /// API sessions keep their own history, but never store an API key in configuration.
    /// Per-model env_key takes precedence over cached login tokens in the official CLI.
    static func prepareAPIKeyRuntime(_ runtime: APIKeyRuntime, model: String) throws {
        guard !model.isEmpty, model.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./:").contains($0) }) else {
            throw CodexConnection.error("Choose a valid Grok API model identifier.")
        }
        let fm = FileManager.default
        try fm.createDirectory(at: runtime.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let config = """
        [auth]
        preferred_method = "api_key"
        [cli]
        auto_update = false
        use_leader = false
        [endpoints]
        xai_api_base_url = "https://api.x.ai/v1"
        [model."\(model)"]
        model = "\(model)"
        base_url = "https://api.x.ai/v1"
        api_base_url = "https://api.x.ai/v1"
        env_key = "XAI_API_KEY"
        api_backend = "responses"
        """
        let path = runtime.directory.appendingPathComponent("config.toml")
        try Data(config.utf8).write(to: path, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
    }

    nonisolated static func environment(for apiKey: String?, runtimeDirectory: URL? = nil,
                                        inheriting base: [String: String]) -> [String: String] {
        guard let apiKey else { return base }
        var env = base
        let routes = ["GROK_CONFIG", "GROK_CONFIG_PATH", "GROK_HOME", "GROK_LEADER", "GROK_LEADER_SOCKET",
                      "GROK_CLI_CHAT_PROXY_BASE_URL", "GROK_XAI_API_BASE_URL", "GROK_WEB_BASE_URL",
                      "GROK_MODELS_BASE_URL", "GROK_MODELS_LIST_URL", "GROK_CODE_XAI_API_KEY",
                      "XAI_BASE_URL", "XAI_API_BASE", "GROK_DEBUG_LOG", "GROK_LOG_FILE", "GROK_TRACE_UPLOAD_URL"]
        for variable in Array(env.keys) where routes.contains(variable) || variable.hasPrefix("GROK_AUTH_") || variable.hasPrefix("GROK_OIDC_") {
            env.removeValue(forKey: variable)
        }
        env[apiKeyVariable] = apiKey
        env["GROK_XAI_API_BASE_URL"] = "https://api.x.ai/v1"
        if let runtimeDirectory { env["GROK_HOME"] = runtimeDirectory.path }
        return env
    }

    /// Refuse incompatible managed layers rather than let them silently reroute an explicit key.
    /// `inspect` is metadata-only and receives no secret. Unsupported older CLIs fail closed.
    static func validateAPIKeyConfiguration(executable: URL, project: URL, runtime: APIKeyRuntime,
                                            environment: [String: String],
                                            inspection: GrokConfigurationInspection = GrokConfigurationInspection()) async throws {
        var inspectionEnvironment = environment
        inspectionEnvironment.removeValue(forKey: apiKeyVariable)
        let output = try await inspection.run(executable: executable, project: project, environment: inspectionEnvironment)
        try Task.checkCancellation()
        guard output.status == 0,
              let configuration = (try? JSONSerialization.jsonObject(with: output.data)) as? [String: Any],
              let sources = configuration["configSources"] as? [String: Any],
              let layers = sources["layers"] as? [[String: Any]] else {
            throw CodexConnection.error("Could not verify Grok API-key configuration. Update the Grok CLI and try again.")
        }
        let expected = runtime.directory.appendingPathComponent("config.toml").resolvingSymlinksInPath().path
        guard !layers.isEmpty, layers.allSatisfy({ layer in
            guard let path = layer["path"] as? String else { return false }
            return URL(fileURLWithPath: path).resolvingSymlinksInPath().path == expected
        }) else {
            throw CodexConnection.error("Additional Grok configuration could override this API key or its destination. Use the existing sign-in or review the managed/project Grok settings before connecting an API key.")
        }
        if let policy = configuration["loginPolicy"] as? [String: Any],
           policy["disableApiKeyAuth"] as? Bool == true || policy["disable_api_key_auth"] as? Bool == true
            || policy["apiKeyAuthDisabled"] as? Bool == true {
            throw CodexConnection.error("Managed Grok settings require an existing sign-in instead of an API key.")
        }
    }
}

/// One bounded metadata subprocess. Cancellation always waits for it to exit;
/// stdout uses a private file so a full pipe cannot stall cleanup.
final class GrokConfigurationInspection: @unchecked Sendable {
    struct Output: Sendable { let data: Data; let status: Int32 }
    private enum StopReason { case cancelled, timedOut }
    private let lock = NSLock()
    private let timeout: TimeInterval
    private var process: Process?
    private var reason: StopReason?
    private var finished = false

    init(timeout: TimeInterval = 10) { self.timeout = timeout }

    func run(executable: URL, project: URL, environment: [String: String]) async throws -> Output {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do { continuation.resume(returning: try self.perform(executable: executable, project: project, environment: environment)) }
                    catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: {
            self.cancel()
        }
    }

    func cancel() { requestStop(.cancelled) }

    private func requestStop(_ requested: StopReason) {
        lock.lock()
        guard !finished, reason == nil else { lock.unlock(); return }
        reason = requested
        let task = process
        lock.unlock()
        guard let task, task.isRunning else { return }
        task.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) {
            if task.isRunning { kill(task.processIdentifier, SIGKILL) }
        }
    }

    private func perform(executable: URL, project: URL, environment: [String: String]) throws -> Output {
        defer {
            lock.lock(); finished = true; process = nil; lock.unlock()
        }
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("thoughtstream-grok-inspect-" + UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: directory) }
        let outputURL = directory.appendingPathComponent("output.json")
        guard fm.createFile(atPath: outputURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw Self.error("Could not prepare the Grok configuration check.")
        }
        let output = try FileHandle(forWritingTo: outputURL)
        defer { try? output.close() }
        let task = Process()
        task.executableURL = executable; task.currentDirectoryURL = project
        task.arguments = ["inspect", "--json"]; task.environment = environment
        task.standardInput = FileHandle.nullDevice; task.standardOutput = output; task.standardError = FileHandle.nullDevice
        lock.lock()
        if reason != nil { lock.unlock(); throw CancellationError() }
        do { try task.run() }
        catch {
            lock.unlock()
            throw Self.error("Could not check Grok API-key configuration. Update the Grok CLI and try again.")
        }
        process = task
        lock.unlock()
        let timer = DispatchWorkItem { [weak self] in self?.requestStop(.timedOut) }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        task.waitUntilExit()
        timer.cancel()
        lock.lock(); let stopped = reason; lock.unlock()
        switch stopped {
        case .cancelled: throw CancellationError()
        case .timedOut: throw Self.error("The Grok configuration check timed out. No prompt was sent; try again.")
        case nil: return Output(data: try Data(contentsOf: outputURL), status: task.terminationStatus)
        }
    }

    private static func error(_ message: String) -> NSError {
        NSError(domain: "ThoughtStream", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
