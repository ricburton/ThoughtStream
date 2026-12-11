import Foundation

/// Provider discovery is cached separately from models explicitly added by the
/// user. Refreshing availability must never erase a custom model or chat choice.
@MainActor
final class ModelCatalog {
    private let defaults: UserDefaults?
    private var discovered: [AgentProvider: [[String: Any]]] = [:]
    private var custom: [AgentProvider: [[String: Any]]] = [:]
    private var refreshed: [AgentProvider: Date] = [:]
    private var checkedThisLaunch = Set<AgentProvider>()
    static let refreshInterval: TimeInterval = 15 * 60

    init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        for provider in AgentProvider.allCases {
            discovered[provider] = Self.decode(defaults?.data(forKey: Self.key(provider, "discovered")))
            custom[provider] = Self.decode(defaults?.data(forKey: Self.key(provider, "custom")))
            refreshed[provider] = defaults?.object(forKey: Self.key(provider, "refreshed")) as? Date
        }
    }

    func models(for provider: AgentProvider) -> [[String: Any]] {
        let available = discovered[provider] ?? []
        let fallback: [[String: Any]]
        switch provider {
        case .claude: fallback = InferenceSettings.claudeModels.map { ["model": $0.id, "displayName": $0.name] }
        case .gemini: fallback = Self.geminiRecords
        case .grok: fallback = Self.grokRecords
        case .codex: fallback = [["model": InferenceSettings.preferred.model, "displayName": InferenceSettings.preferred.displayName]]
        // Only what is actually on this Mac. An empty list is the truth.
        case .local: fallback = []
        }
        // Keep the new release available with an older CLI's cached list, too.
        let seed: [[String: Any]] = provider == .codex
            ? [["model": InferenceSettings.preferred.model, "displayName": InferenceSettings.preferred.displayName]]
            : provider == .claude
            ? [["model": InferenceSettings.claudePreferredModel, "displayName": "Fable 5.2"]]
            : provider == .gemini ? Self.geminiRecords
            : provider == .grok ? [["model": InferenceSettings.grokPreferredModel, "displayName": "Grok 4.7",
                                    "supportedReasoningEfforts": InferenceSettings.grokEfforts.map { ["reasoningEffort": $0] },
                                    "defaultReasoningEffort": "xhigh"]] : []
        var seen = Set<String>()
        return ((available.isEmpty ? fallback : available) + seed + (custom[provider] ?? [])).filter {
            guard let id = Self.identifier($0), seen.insert(id).inserted else { return false }
            return true
        }.map { record in
            var record = record
            if let id = Self.identifier(record), let name = custom[provider]?.first(where: { Self.identifier($0) == id })?["displayName"] {
                record["displayName"] = name
            }
            return record
        }
    }

    func update(_ records: [[String: Any]], for provider: AgentProvider) {
        var seen = Set<String>()
        let valid = records.compactMap { record -> [String: Any]? in
            guard let id = Self.identifier(record), seen.insert(id).inserted else { return nil }
            var record = record; record["model"] = id
            return record
        }
        // A cloud provider returning nothing is a failed read. Local runtimes
        // really can have no models, or stop; don't offer ones that are gone.
        guard !valid.isEmpty || provider == .local, let data = try? JSONSerialization.data(withJSONObject: valid) else { return }
        discovered[provider] = valid; refreshed[provider] = Date()
        checkedThisLaunch.insert(provider)
        defaults?.set(data, forKey: Self.key(provider, "discovered"))
        defaults?.set(refreshed[provider], forKey: Self.key(provider, "refreshed"))
    }

    @discardableResult
    func add(id: String, name: String, for provider: AgentProvider) throws -> String {
        let id = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, id.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else {
            throw CodexConnection.error("Enter a model ID without spaces, such as claude-fable-5-2.")
        }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var records = custom[provider] ?? []
        records.removeAll { Self.identifier($0) == id }
        records.append(["model": id, "displayName": name.isEmpty ? id : name])
        let data = try JSONSerialization.data(withJSONObject: records)
        custom[provider] = records
        defaults?.set(data, forKey: Self.key(provider, "custom"))
        return id
    }

    func needsRefresh(for provider: AgentProvider, now: Date = Date()) -> Bool {
        guard checkedThisLaunch.contains(provider), let date = refreshed[provider] else { return true }
        return now.timeIntervalSince(date) >= Self.refreshInterval
    }

    /// Account-scoped availability must not survive a credential change. User
    /// additions and explicit conversation settings belong to the user, though.
    func invalidateAvailability(for provider: AgentProvider) {
        discovered.removeValue(forKey: provider)
        refreshed.removeValue(forKey: provider)
        checkedThisLaunch.remove(provider)
        defaults?.removeObject(forKey: Self.key(provider, "discovered"))
        defaults?.removeObject(forKey: Self.key(provider, "refreshed"))
    }

    static func identifier(_ record: [String: Any]) -> String? {
        guard let id = record["model"] as? String ?? record["id"] as? String,
              !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return id
    }
    static var geminiRecords: [[String: Any]] {
        InferenceSettings.geminiModels.map { ["model": $0.id, "displayName": $0.name] }
    }
    static var grokRecords: [[String: Any]] {
        let efforts = InferenceSettings.grokEfforts.map { ["reasoningEffort": $0] }
        return InferenceSettings.grokModels.map {
            ["model": $0.id, "displayName": $0.name, "supportedReasoningEfforts": efforts, "defaultReasoningEffort": "xhigh"]
        }
    }
    private static func key(_ provider: AgentProvider, _ kind: String) -> String { "thoughtstream.models.\(provider.rawValue).\(kind)" }
    private static func decode(_ data: Data?) -> [[String: Any]] {
        guard let data else { return [] }
        return (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []
    }
}

@MainActor
enum ProviderModelDiscovery {
    /// A fresh transport reads capabilities without attaching to a chat,
    /// submitting a prompt, or changing the running conversation's model.
    static func models(for provider: AgentProvider, executable: URL) async throws -> [[String: Any]] {
        // API-key discovery reads Google's model list without generating a
        // response. CLI sign-in still uses the release catalog and custom IDs.
        if provider == .gemini {
            if let key = GeminiConnection.sessionAPIKey { return try await GeminiConnection.models(apiKey: key) }
            return ModelCatalog.geminiRecords
        }
        if provider == .grok { return try await GrokConnection.listModels(executable: executable) }
        if provider == .local {
            await LocalModelRegistry.shared.refresh()
            return LocalModelRegistry.shared.records
        }
        let project = FileManager.default.temporaryDirectory.appendingPathComponent("thoughtstream-models-\(UUID())")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: project) }
        if provider == .claude {
            let runtime = ClaudeConnection()
            var result: [[String: Any]] = []
            runtime.onModels = { result = $0 }
            defer { runtime.stop() }
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                let settings = InferenceSettings(model: InferenceSettings.claudePreferredModel, effort: "high", tier: "default")
                try await runtime.start(executable: executable, project: project, settings: settings, resume: nil, discoveryOnly: true)
                try Task.checkCancellation()
            } onCancel: { Task { @MainActor in runtime.stop() } }
            guard !result.isEmpty else { throw CodexConnection.error("Claude Code returned no models. Your saved models are still available.") }
            return result
        }
        let runtime = CodexConnection()
        defer { runtime.stop() }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await runtime.start(executable: executable, project: project)
            let result = try await runtime.listModels()
            guard !result.isEmpty else { throw CodexConnection.error("Codex returned no models. Your saved models are still available.") }
            return result
        } onCancel: { Task { @MainActor in runtime.stop() } }
    }
}
