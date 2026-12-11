import Foundation

extension GeminiConnection {
    static var sessionAPIKey: String?
    nonisolated static let apiKeyVariable = "GEMINI_API_KEY"
    nonisolated static let apiSessionPrefix = "gemini-api:"
    nonisolated static let antigravityAPISessionPrefix = apiSessionPrefix + "agy:"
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
                guard let id = chatModelID(from: model), seen.insert(id).inserted else { continue }
                records.append(["model": id, "displayName": model["displayName"] as? String ?? id])
            }
            page = (result["nextPageToken"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            if let page, (!pages.insert(page).inserted || pages.count > 20) {
                throw CodexConnection.error("Gemini returned an incomplete model list. Try again.")
            }
        } while page != nil
        return records
    }

    static func chatModelID(from metadata: [String: Any]) -> String? {
        guard let name = metadata["name"] as? String, name.hasPrefix("models/"),
              (metadata["supportedGenerationMethods"] as? [String])?.contains("generateContent") == true else {
            return nil
        }
        let id = String(name.dropFirst("models/".count))
        guard !id.isEmpty else { return nil }
        for key in ["inputModalities", "outputModalities"] {
            if let modalities = metadata[key] as? [String], !modalities.isEmpty,
               !modalities.contains(where: { $0.caseInsensitiveCompare("text") == .orderedSame }) { return nil }
        }
        // v1beta models.list also returns specialized resources without any
        // modality fields. Music, speech and transcription need a media flow.
        // Hosted agents use the Interactions API's agent parameter.
        let components = id.split(separator: "-")
        let speech = id.hasPrefix("gemini-") && (components.contains("tts") || components.contains("transcribe"))
        let specialized = ["lyria-", "imagen-", "veo-", "antigravity-preview-", "deep-research-preview-",
                           "deep-research-max-preview-"].contains(where: id.hasPrefix)
        return speech || specialized ? nil : id
    }

    /// Empty values deliberately prevent a project .env from restoring a competing route.
    nonisolated static func environment(for apiKey: String?, runtimeDirectory: URL? = nil, antigravity: Bool = false,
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
        if antigravity {
            env["GOOGLE_GEMINI_BASE_URL"] = "https://generativelanguage.googleapis.com"
            env.removeValue(forKey: "AGY_ADC_AUTH")
            env.removeValue(forKey: "AGY_LLM_GATEWAY_URL")
            env.removeValue(forKey: "AGY_LLM_GATEWAY_PROXY_URL")
            // agy stores settings and conversations under ~/.gemini/antigravity-cli.
            // Give API-key conversations their own profile without changing the user's CLI.
            if let runtimeDirectory { env["HOME"] = runtimeDirectory.path }
        } else {
            env["GEMINI_CLI_AUTH_OVERRIDE"] = "gemini-api-key"
            if let runtimeDirectory { env["GEMINI_CLI_HOME"] = runtimeDirectory.path }
        }
        return env
    }

    /// agy otherwise accepts only its known aliases. A Gemini API model resource
    /// sends the exact model to the fixed Google endpoint, including new releases.
    static func apiModel(_ id: String, antigravity: Bool) throws -> String {
        let alphanumerics = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        let allowed = alphanumerics.union(CharacterSet(charactersIn: "._-~"))
        guard let first = id.unicodeScalars.first, alphanumerics.contains(first),
              id.unicodeScalars.allSatisfy(allowed.contains) else {
            throw CodexConnection.error("Enter the Gemini API model ID, such as gemini-4-neon.")
        }
        return antigravity ? "gemini-api://models/" + id : id
    }

    struct APIKeyRuntime {
        let identifier: String
        let directory: URL
        let resume: String?
        let prefix: String
        func sessionID(_ id: String) -> String { prefix + identifier + ":" + id }
    }

    static func apiRuntime(resume: String?, root: URL, antigravity: Bool = false) throws -> APIKeyRuntime {
        let prefix = antigravity ? antigravityAPISessionPrefix : apiSessionPrefix
        var identifier = UUID().uuidString
        var providerID: String?
        if let resume {
            guard resume.hasPrefix(prefix) else {
                throw CodexConnection.error("This Gemini chat uses your existing sign-in. Start a new chat to use an API key, or reconnect the existing sign-in to resume it.")
            }
            let parts = resume.dropFirst(prefix.count).split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, UUID(uuidString: String(parts[0])) != nil, !parts[1].isEmpty else {
                throw CodexConnection.error("This Gemini API chat has an invalid session identifier.")
            }
            identifier = String(parts[0]); providerID = String(parts[1])
        }
        return APIKeyRuntime(identifier: identifier, directory: root.appendingPathComponent(identifier, isDirectory: true), resume: providerID, prefix: prefix)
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
