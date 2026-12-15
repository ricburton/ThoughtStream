import Foundation

enum AgentProvider: String, CaseIterable, Codable {
    case codex, claude, gemini, grok, ergo, local, openrouter
    var label: String {
        switch self {
        case .codex: return "Codex"
        case .claude: return "Claude Code"
        case .gemini: return "Gemini"
        case .grok: return "Grok"
        case .ergo: return "Amazon Ergo"
        case .local: return "Local Model"
        case .openrouter: return "OpenRouter"
        }
    }
    /// A local model runs on this Mac and keeps working with no Internet.
    var needsInternet: Bool { self != .local }
    static var selected: AgentProvider {
        AgentProvider(rawValue: UserDefaults.standard.string(forKey: "thoughtstream.provider") ?? "") ?? .codex
    }
    func select() { UserDefaults.standard.set(rawValue, forKey: "thoughtstream.provider") }
    var accessLabel: String {
        if AccessMode.selected == .fullAccess { return "Full access · no approvals" }
        switch self {
        case .claude: return "Claude permissions · ask before actions"
        case .gemini: return "Gemini · actions requiring approval are blocked"
        case .grok: return "Grok · actions requiring approval are refused"
        case .ergo: return "Amazon Ergo · " + AccessMode.selected.label
        case .local: return "Local tools · ask before actions"
        case .openrouter: return "OpenRouter tools · ask before actions"
        case .codex: return AccessMode.selected.label
        }
    }
}
