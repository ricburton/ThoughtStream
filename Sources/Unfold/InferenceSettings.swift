import Foundation

struct InferenceSettings: Codable, Equatable {
    var model: String
    var effort: String
    var tier: String

    // Verified against Codex 0.177.1 model/list and official model docs on 2026-12-11.
    static let preferred = InferenceSettings(model: "gpt-6.3-astra", effort: "high", tier: "default")
    /// Verified against docs.x.ai/developers/models and `grok models` on 2026-11-26.
    /// Grok 4.7 is the flagship. Extra High is the strongest effort that model advertises.
    static let grokPreferredModel = "grok-4.7"
    static let grokModels: [(id: String, name: String)] = [
        ("grok-4.7", "Grok 4.7"), ("grok-4.7-build-fast", "Grok 4.7 Fast"),
        ("grok-4.6", "Grok 4.6"), ("grok-4.5", "Grok 4.5"), ("grok-4.3", "Grok 4.3")]
    static let grokEfforts = ["xhigh", "high", "medium", "low"]
    // AWS Ergo launch documentation, 2026-12-01. Calls require an inference profile.
    static let ergoPreferredModel = "global.amazon.ergo-1.0"
    static let ergoModels: [(id: String, name: String)] = [
        ("global.amazon.ergo-1.0", "Ergo 1.0"), ("us.amazon.ergo-1.0", "Ergo 1.0 · US")]
    static let ergoEfforts = ["max", "xhigh", "high", "medium", "low"]
    static let geminiPreferredModel = "gemini-4-carbon"
    static let geminiModels: [(id: String, name: String)] = [
        ("gemini-4-carbon", "Gemini 4 Carbon"), ("gemini-4-neon", "Gemini 4 Neon"),
        ("gemini-4-hydrogen", "Gemini 4 Hydrogen"), ("gemini-4-argon", "Gemini 4 Argon"),
        ("gemini-3.8-flash", "Gemini 3.8 Flash")]
    /// Most capable Claude model; Claude Code's own list replaces this catalog once connected.
    static let claudePreferredModel = "claude-fable-5-2"
    static let claudeModels: [(id: String, name: String)] = [
        ("claude-fable-5-2", "Fable 5.2"), ("claude-fable-5-1[1m]", "Fable 5.1"), ("claude-fable-5", "Fable 5"),
        ("opus", "Opus 5.5"), ("claude-opus-5", "Opus 5"), ("claude-opus-4-8", "Opus 4.8"),
        ("claude-opus-4-7", "Opus 4.7"), ("claude-opus-4-6", "Opus 4.6"),
        ("sonnet", "Sonnet 5.5"), ("claude-sonnet-5", "Sonnet 5"), ("claude-sonnet-4-6", "Sonnet 4.6"),
        ("haiku", "Haiku 5.5"), ("claude-haiku-4-5-20251001", "Haiku 4.5")]
    static let claudeEfforts = ["low", "medium", "high", "xhigh", "max"]
    static func tiers(for provider: AgentProvider, model: String = "", in catalog: [[String: Any]] = []) -> [String] {
        switch provider {
        case .claude: return ["default", "fast"]
        case .local, .gemini, .grok, .ergo, .openrouter: return ["default"]
        case .codex: return codexTiers(for: model, in: catalog)
        }
    }
    /// Standard is safe before discovery. Accelerated tiers require this runtime's
    /// model/account catalog, rather than general API availability.
    static func codexTiers(for model: String, in catalog: [[String: Any]]) -> [String] {
        guard let record = catalog.first(where: { ($0["model"] as? String ?? $0["id"] as? String) == model }) else {
            return ["default"]
        }
        let advertised = (record["additionalSpeedTiers"] as? [String] ?? [])
            + (record["serviceTiers"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
        let supported = Set(advertised.map { $0 == "priority" ? "fast" : $0 })
        return ["default", "fast", "ultrafast"].filter { $0 == "default" || supported.contains($0) }
    }
    static func resolvedCodexTier(_ tier: String, supported: [String]) -> String {
        let requested = tier == "priority" ? "fast" : tier
        return supported.contains(requested) ? requested : supported.contains("fast") ? "fast" : "default"
    }
    func resolvingCodexTier(in catalog: [[String: Any]]) -> InferenceSettings {
        var resolved = self
        resolved.tier = Self.resolvedCodexTier(tier, supported: Self.codexTiers(for: model, in: catalog))
        return resolved
    }
    /// An explicit model change can require a different effort. With no
    /// advertised choices, retain the user's value for custom/future models.
    func resolvingEffort(in catalog: [[String: Any]]) -> InferenceSettings {
        guard let record = Self.modelRecord(for: model, in: catalog) else { return self }
        let efforts = (record["supportedReasoningEfforts"] as? [[String: Any]] ?? [])
            .compactMap { $0["reasoningEffort"] as? String }.filter { !$0.isEmpty }
        guard let first = efforts.first, !efforts.contains(effort) else { return self }
        var resolved = self
        let suggested = record["defaultReasoningEffort"] as? String
        resolved.effort = suggested.flatMap { efforts.contains($0) ? $0 : nil } ?? first
        return resolved
    }
    static func modelRecord(for model: String, in catalog: [[String: Any]]) -> [String: Any]? {
        catalog.first { ($0["model"] as? String ?? $0["id"] as? String) == model }
            ?? catalog.first { $0["value"] as? String == model || $0["resolvedModel"] as? String == model }
    }
    static func supportsClaudeFastMode(_ model: String, in catalog: [[String: Any]] = []) -> Bool {
        if let supported = modelRecord(for: model, in: catalog)?["supportsFastMode"] as? Bool { return supported }
        let name = model.lowercased().components(separatedBy: "[")[0]
        return name == "opus" || name.range(of: #"^(?:claude-)?opus-(?:4[.-]8|5(?:[.-]5)?)(?:-\d{8})?$"#, options: .regularExpression) != nil
    }
    static func savedModel(for provider: AgentProvider, in defaults: UserDefaults = .standard) -> String? {
        let key = provider == .codex ? "unfold.inference.model" : "thoughtstream.\(provider.rawValue).model"
        return defaults.string(forKey: key)
    }
    static func load(from defaults: UserDefaults = .standard, provider: AgentProvider = .codex) -> InferenceSettings {
        if provider == .openrouter {
            // Choose from the live catalog, rather than pinning a model that
            // may be unavailable or unsuitable for this OpenRouter account.
            return InferenceSettings(model: defaults.string(forKey: "thoughtstream.openrouter.model") ?? "", effort: "default", tier: "default")
        }
        if provider == .gemini {
            return InferenceSettings(model: defaults.string(forKey: "thoughtstream.gemini.model") ?? geminiPreferredModel,
                                     effort: "default", tier: "default")
        }
        if provider == .grok {
            return InferenceSettings(model: defaults.string(forKey: "thoughtstream.grok.model") ?? grokPreferredModel,
                                     effort: defaults.string(forKey: "thoughtstream.grok.effort") ?? "xhigh",
                                     tier: "default")
        }
        if provider == .ergo {
            return InferenceSettings(model: defaults.string(forKey: "thoughtstream.ergo.model") ?? ergoPreferredModel,
                                     effort: defaults.string(forKey: "thoughtstream.ergo.effort") ?? ergoEfforts[0],
                                     tier: "default")
        }
        if provider == .local {
            // Empty until a local model is chosen; the first one found is used then.
            return InferenceSettings(model: defaults.string(forKey: "thoughtstream.local.model") ?? "", effort: "default", tier: "default")
        }
        if provider == .claude {
            let migrated = defaults.bool(forKey: "thoughtstream.claude.preferredModelMigrated")
            let model = claudeModel(saved: defaults.string(forKey: "thoughtstream.claude.model"), migrated: migrated)
            if !migrated {
                defaults.set(model, forKey: "thoughtstream.claude.model")
                defaults.set(true, forKey: "thoughtstream.claude.preferredModelMigrated")
            }
            let tier = defaults.string(forKey: "thoughtstream.claude.tier") ?? "default"
            return InferenceSettings(model: model,
                                     effort: defaults.string(forKey: "thoughtstream.claude.effort") ?? "high",
                                     tier: tier == "fast" ? "fast" : "default")
        }
        let saved = InferenceSettings(
            model: defaults.string(forKey: "unfold.inference.model") ?? preferred.model,
            effort: defaults.string(forKey: "unfold.inference.effort") ?? preferred.effort,
            tier: defaults.string(forKey: "unfold.inference.tier") ?? preferred.tier)
        // Upgrade the former new-chat default once. Existing conversations have
        // their own settings, and a later manual choice of the old model sticks.
        let astra63Migration = "thoughtstream.codex.astra63DefaultMigrated"
        if !defaults.bool(forKey: astra63Migration) {
            defaults.set(true, forKey: astra63Migration)
            if saved == InferenceSettings(model: "gpt-6-astra", effort: "high", tier: "default") {
                preferred.save(to: defaults)
                return preferred
            }
        }
        // Move the previous new-chat default to the capability-first default.
        // Per-conversation settings are stored separately and remain unchanged.
        if saved == InferenceSettings(model: "gpt-6.1-sol", effort: "high", tier: "default"),
           !defaults.bool(forKey: "thoughtstream.codex.capabilityDefaultMigrated") {
            preferred.save(to: defaults)
            defaults.set(true, forKey: "thoughtstream.codex.capabilityDefaultMigrated")
            return preferred
        }
        defaults.set(true, forKey: "thoughtstream.codex.capabilityDefaultMigrated")
        return saved
    }
    /// "sonnet" was the implicit default before the full catalog; it moves once to the most capable model.
    static func claudeModel(saved: String?, migrated: Bool) -> String {
        guard let saved, migrated || saved != "sonnet" else { return claudePreferredModel }
        return saved
    }
    func save(to defaults: UserDefaults = .standard, provider: AgentProvider = .codex) {
        if provider == .openrouter {
            if !model.isEmpty { defaults.set(model, forKey: "thoughtstream.openrouter.model") }
            return
        }
        if provider == .gemini {
            defaults.set(model, forKey: "thoughtstream.gemini.model")
            return
        }
        if provider == .grok {
            defaults.set(model, forKey: "thoughtstream.grok.model")
            defaults.set(effort, forKey: "thoughtstream.grok.effort")
            return
        }
        if provider == .ergo {
            defaults.set(model, forKey: "thoughtstream.ergo.model")
            defaults.set(effort, forKey: "thoughtstream.ergo.effort")
            return
        }
        if provider == .local {
            if !model.isEmpty { defaults.set(model, forKey: "thoughtstream.local.model") }
            return
        }
        if provider == .claude {
            defaults.set(model, forKey: "thoughtstream.claude.model")
            defaults.set(effort, forKey: "thoughtstream.claude.effort")
            // Preserve intent; the connected runtime checks model capabilities.
            defaults.set(tier == "fast" ? "fast" : "default", forKey: "thoughtstream.claude.tier")
            return
        }
        defaults.set(model, forKey: "unfold.inference.model")
        defaults.set(effort, forKey: "unfold.inference.effort")
        defaults.set(tier, forKey: "unfold.inference.tier")
    }
    var displayName: String {
        if let name = Self.geminiModels.first(where: { $0.id == model })?.name { return name }
        if let name = Self.grokModels.first(where: { $0.id == model })?.name { return name }
        if let name = Self.ergoModels.first(where: { $0.id == model })?.name { return name }
        if model == "gpt-6.3-astra" { return "GPT-6.3 Astra" }
        if model == "gpt-6-astra" { return "GPT-6 Astra" }
        if model == "gpt-6.1-sol" { return "GPT-6.1 Sol" }
        if LocalModel.split(model) != nil { return LocalModel.shortName(model) }
        return Self.claudeModels.first { $0.id == model }?.name ?? model
    }
    var summary: String { "\(displayName) · \(effort.capitalized) · \(tier == "default" ? "Standard" : tier.capitalized)" }
    var threadParameters: [String: Any] {
        ["model": model, "serviceTier": tier, "config": ["model_reasoning_effort": effort]]
    }
    var turnParameters: [String: Any] { ["model": model, "effort": effort, "serviceTier": tier] }
}
