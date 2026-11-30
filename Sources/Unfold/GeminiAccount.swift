import Foundation

extension GeminiConnection {
    static var sessionAPIKey: String?
    nonisolated static let apiKeyVariable = "GEMINI_API_KEY"
    nonisolated static let apiSessionPrefix = "gemini-api:"
    static var apiRuntimeDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/UnfoldNative/GeminiAPI", isDirectory: true)
    }
    private static let modelsURL = URL(string: "https://generativelanguage.googleapis.com/v1beta/models")!

    // https://ai.google.dev/api/models — listing metadata does not generate tokens.
    static func checkAPIKey(_ key: String, configuration: URLSessionConfiguration = .ephemeral) async throws {
        var components = URLComponents(url: modelsURL, resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "pageSize", value: "1")]
        _ = try await ProviderAPIKeyHTTP.json(url: components.url!, key: key, header: "x-goog-api-key",
                                              provider: "Gemini", configuration: configuration)
    }

    static func models(apiKey: String, configuration: URLSessionConfiguration = .ephemeral) async throws -> [[String: Any]] {
        var records: [[String: Any]] = [], seen = Set<String>(), pages = Set<String>()
        var page: String?
        repeat {
            var components = URLComponents(url: modelsURL, resolvingAgainstBaseURL: false)!
            components.queryItems = [URLQueryItem(name: "pageSize", value: "1000")]
            if let page { components.queryItems!.append(URLQueryItem(name: "pageToken", value: page)) }
            let result = try await ProviderAPIKeyHTTP.json(url: components.url!, key: apiKey, header: "x-goog-api-key",
                                                           provider: "Gemini", configuration: configuration)
            guard let models = result["models"] as? [[String: Any]] else {
                throw CodexConnection.error("Gemini returned an unreadable model list.")
            }
            for model in models {
                guard (model["supportedGenerationMethods"] as? [String])?.contains("generateContent") == true,
                      let name = model["name"] as? String, name.hasPrefix("models/") else { continue }
                let id = String(name.dropFirst(7))
                guard !id.isEmpty, seen.insert(id).inserted else { continue }
                records.append(["model": id, "displayName": model["displayName"] as? String ?? id])
            }
            page = (result["nextPageToken"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            if let page, (!pages.insert(page).inserted || pages.count > 20) {
                throw CodexConnection.error("Gemini returned an incomplete model list. Try again.")
            }
        } while page != nil
        return records
    }

    /// Empty values deliberately prevent a project .env from restoring a competing route.
    nonisolated static func environment(for apiKey: String?, runtimeDirectory: URL? = nil,
                                        inheriting base: [String: String]) -> [String: String] {
        guard let apiKey else { return base }
        var env = base
        for variable in ["GOOGLE_API_KEY", "GOOGLE_APPLICATION_CREDENTIALS", "GOOGLE_GEMINI_BASE_URL",
                         "GOOGLE_VERTEX_BASE_URL", "GOOGLE_CLOUD_PROJECT", "GOOGLE_CLOUD_LOCATION",
                         "GEMINI_API_KEY_AUTH_HEADER", "GEMINI_API_KEY_BASE_URL", "GEMINI_API_KEY_MODEL_ID"] {
            env[variable] = ""
        }
        env["GOOGLE_GENAI_USE_GCA"] = "false"
        env["GOOGLE_GENAI_USE_VERTEXAI"] = "false"
        env["CLOUD_SHELL"] = "false"
        env["GEMINI_CLI_USE_COMPUTE_ADC"] = "false"
        env["DEBUG"] = ""
        env["NODE_DEBUG"] = ""
        env[apiKeyVariable] = apiKey
        if let runtimeDirectory { env["GEMINI_CLI_HOME"] = runtimeDirectory.path }
        return env
    }

    struct APIKeyRuntime {
        let identifier: String
        let directory: URL
        let resume: String?
        func sessionID(_ id: String) -> String { GeminiConnection.apiSessionPrefix + identifier + ":" + id }
    }

    static func apiRuntime(resume: String?, root: URL) throws -> APIKeyRuntime {
        var identifier = UUID().uuidString
        var providerID: String?
        if let resume {
            guard resume.hasPrefix(apiSessionPrefix) else {
                throw CodexConnection.error("This Gemini chat uses your existing sign-in. Start a new chat to use an API key, or reconnect the existing sign-in to resume it.")
            }
            let parts = resume.dropFirst(apiSessionPrefix.count).split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, UUID(uuidString: String(parts[0])) != nil, !parts[1].isEmpty else {
                throw CodexConnection.error("This Gemini API chat has an invalid session identifier.")
            }
            identifier = String(parts[0]); providerID = String(parts[1])
        }
        return APIKeyRuntime(identifier: identifier, directory: root.appendingPathComponent(identifier, isDirectory: true), resume: providerID)
    }

    static func systemSettingsURL(in environment: [String: String]) -> URL {
        URL(fileURLWithPath: environment["GEMINI_CLI_SYSTEM_SETTINGS_PATH"].flatMap { $0.isEmpty ? nil : $0 }
            ?? "/Library/Application Support/GeminiCli/settings.json")
    }

    /// The official CLI gives selectedType precedence over environment detection.
    /// Its documented GEMINI_CLI_HOME keeps API configuration/history separate.
    /// Refuse higher-precedence settings rather than silently using another route.
    static func prepareAPIKeyRuntime(_ runtime: APIKeyRuntime, project: URL, systemSettings: URL) throws {
        let fm = FileManager.default
        let projectSettings = project.appendingPathComponent(".gemini/settings.json")
        if fm.fileExists(atPath: systemSettings.path) || fm.fileExists(atPath: projectSettings.path) {
            throw CodexConnection.error("Additional Gemini settings could override this API key or its destination. Use the existing sign-in or review the managed/project Gemini settings before connecting an API key.")
        }
        let directory = runtime.directory.appendingPathComponent(".gemini", isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let settings = directory.appendingPathComponent("settings.json")
        let value: [String: Any] = [
            "security": ["auth": ["selectedType": "gemini-api-key", "enforcedType": "gemini-api-key", "useExternal": false]],
            "advanced": ["ignoreLocalEnv": true],
            "general": ["enableAutoUpdate": false],
        ]
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]).write(to: settings, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: settings.path)
    }
}
