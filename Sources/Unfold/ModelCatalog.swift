import Foundation

enum GeminiCatalogSource: String {
    case antigravity, legacy, antigravityGoogle, legacyGoogle, apiKey

    @MainActor
    static func current(executable: URL?) -> Self {
        if GeminiConnection.sessionAPIKey != nil { return .apiKey }
        let antigravity = executable.map(GeminiConnection.isAntigravity) ?? true
        if AccountProvider.gemini.prefersSignIn { return antigravity ? .antigravityGoogle : .legacyGoogle }
        return antigravity ? .antigravity : .legacy
    }
}

/// Refreshing a provider catalog preserves custom IDs and conversation selections.
@MainActor
final class ModelCatalog {
    private let defaults: UserDefaults?
    private var discovered: [AgentProvider: [[String: Any]]] = [:]
    private var custom: [AgentProvider: [[String: Any]]] = [:]
    private var refreshed: [AgentProvider: Date] = [:]
    private var checkedThisLaunch = Set<AgentProvider>()
    static let refreshInterval: TimeInterval = 15 * 60

    private(set) var geminiSource: GeminiCatalogSource = .antigravity

    init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        for provider in AgentProvider.allCases {
            loadAvailability(for: provider)
            custom[provider] = Self.decode(defaults?.data(forKey: Self.key(provider, "custom")))
        }
    }

    func selectGeminiSource(_ source: GeminiCatalogSource) {
        guard source != geminiSource else { return }
        geminiSource = source
        checkedThisLaunch.remove(.gemini)
        loadAvailability(for: .gemini)
    }

    // Pasted keys live only for this app session. Their model IDs must not
    // become the next launch's signed-in catalog.
    private func availabilityKey(for provider: AgentProvider, _ kind: String) -> String? {
        if provider == .gemini {
            guard geminiSource != .apiKey else { return nil }
            return Self.key(provider, geminiSource.rawValue + "." + kind)
        }
        if AccountProvider.allCases.first(where: { $0.agent == provider })?.currentKey != nil { return nil }
        return Self.key(provider, kind)
    }

    private func loadAvailability(for provider: AgentProvider) {
        discovered[provider] = availabilityKey(for: provider, "discovered").map { Self.decode(defaults?.data(forKey: $0)) } ?? []
        refreshed[provider] = availabilityKey(for: provider, "refreshed").flatMap { defaults?.object(forKey: $0) as? Date }
    }

    func models(for provider: AgentProvider) -> [[String: Any]] {
        let available = discovered[provider] ?? []
        let fallback: [[String: Any]]
        switch provider {
        case .claude: fallback = InferenceSettings.claudeModels.map { ["model": $0.id, "displayName": $0.name] }
        case .gemini:
            fallback = [.legacy, .legacyGoogle].contains(geminiSource)
                ? [["model": "auto", "displayName": "Auto"]] : Self.geminiRecords
        case .grok: fallback = Self.grokRecords
        case .ergo: fallback = Self.ergoRecords
        case .codex: fallback = [["model": InferenceSettings.preferred.model, "displayName": InferenceSettings.preferred.displayName]]
        // Only what is actually on this Mac. An empty list is the truth.
        case .local, .openrouter: fallback = []
        }
        // Make the bundled release visible while an older saved catalog refreshes.
        let seed: [[String: Any]] = provider == .codex
            ? [["model": InferenceSettings.preferred.model, "displayName": InferenceSettings.preferred.displayName]] : []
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
        if let key = availabilityKey(for: provider, "discovered") { defaults?.set(data, forKey: key) }
        if let key = availabilityKey(for: provider, "refreshed") { defaults?.set(refreshed[provider], forKey: key) }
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
        for kind in ["discovered", "refreshed"] {
            if let key = availabilityKey(for: provider, kind) { defaults?.removeObject(forKey: key) }
        }
    }

    func defaultModel(for provider: AgentProvider, saved: String?) -> String? {
        let ids = (discovered[provider] ?? []).compactMap(Self.identifier)
        guard !ids.isEmpty else {
            // Before discovery, a preference from another Google transport can
            // be an invalid ID here (for example, an agy effort suffix in the API).
            guard provider == .gemini else { return saved }
            let fallback = models(for: provider).compactMap(Self.identifier)
            return saved.flatMap { fallback.contains($0) ? $0 : nil } ?? fallback.first
        }
        if let saved, ids.contains(saved) || custom[provider]?.contains(where: { Self.identifier($0) == saved }) == true {
            return saved
        }
        let preferred: [String]
        switch provider {
        case .gemini:
            // The API uses base IDs while Antigravity lists each thinking level.
            // Keep a preferred model family when a new chat crosses those routes.
            let efforts = ["-xhigh", "-high", "", "-medium", "-low"]
            var families = InferenceSettings.geminiModels.map(\.id)
            if let saved {
                let suffix = efforts.first { !$0.isEmpty && saved.hasSuffix($0) } ?? ""
                families.insert(String(saved.dropLast(suffix.count)), at: 0)
            }
            preferred = families.flatMap { id in efforts.map { id + $0 } }
        case .codex: preferred = [InferenceSettings.preferred.model, "gpt-6.2-astra", "gpt-6-astra"]
        case .grok: preferred = [InferenceSettings.grokPreferredModel]
        case .claude: preferred = [InferenceSettings.claudePreferredModel]
        case .ergo: preferred = [InferenceSettings.ergoPreferredModel]
        case .local, .openrouter: return saved
        }
        return preferred.first(where: ids.contains) ?? ids.first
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
    static var ergoRecords: [[String: Any]] {
        let efforts = InferenceSettings.ergoEfforts.map { ["reasoningEffort": $0] }
        return InferenceSettings.ergoModels.map {
            ["model": $0.id, "displayName": $0.name, "supportedReasoningEfforts": efforts,
             "defaultReasoningEffort": InferenceSettings.ergoEfforts[0]]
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
        if provider == .openrouter {
            guard let key = OpenRouterConnection.sessionAPIKey else {
                throw CodexConnection.error("Connect your OpenRouter account in Settings → Accounts → OpenRouter to load its models.")
            }
            return try await OpenRouterConnection.models(apiKey: key)
        }
        if provider == .gemini {
            if let key = GeminiConnection.sessionAPIKey { return try await GeminiConnection.models(apiKey: key) }
            return try await GeminiModelDiscovery.models(executable: executable)
        }
        if provider == .grok { return try await GrokConnection.listModels(executable: executable) }
        // AWS publishes Ergo inference profiles rather than a Codex model list.
        // This is a release catalog; connecting a key verifies account access.
        if provider == .ergo { return ModelCatalog.ergoRecords }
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
