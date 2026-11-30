import Foundation

enum AccountProvider: CaseIterable {
    case codex, claude, gemini, grok

    var title: String { agent.label }
    var agent: AgentProvider {
        switch self {
        case .codex: return .codex
        case .claude: return .claude
        case .gemini: return .gemini
        case .grok: return .grok
        }
    }
    var localLabel: String {
        switch self {
        case .codex: return "Local Codex"
        case .claude: return "Local Claude"
        case .gemini: return "Gemini Sign-in"
        case .grok: return "Grok Sign-in"
        }
    }
    var localActionTitle: String {
        switch self {
        case .codex, .claude: return "Connect " + localLabel
        case .gemini, .grok: return "Use Existing Sign-in"
        }
    }
    var keyLabel: String {
        switch self {
        case .codex: return "OpenAI API key"
        case .claude: return "Anthropic API key"
        case .gemini: return "Gemini API key"
        case .grok: return "xAI API key"
        }
    }
    var connectionHint: String {
        switch self {
        case .gemini: return "API keys use Gemini CLI. Existing sign-in uses Antigravity when available."
        case .grok: return "Use your existing Grok CLI sign-in, or connect an xAI API key."
        case .codex, .claude: return "Use your existing " + title + " CLI sign-in, or connect an API key."
        }
    }
    var dashboard: URL {
        switch self {
        case .codex: return URL(string: "https://platform.openai.com/api-keys")!
        case .claude: return URL(string: "https://platform.claude.com/settings/keys")!
        case .gemini: return URL(string: "https://aistudio.google.com/apikey")!
        case .grok: return URL(string: "https://console.x.ai/")!
        }
    }

    @MainActor var currentKey: String? {
        get {
            switch self {
            case .codex: return CodexConnection.sessionAPIKey
            case .claude: return ClaudeConnection.sessionAPIKey
            case .gemini: return GeminiConnection.sessionAPIKey
            case .grok: return GrokConnection.sessionAPIKey
            }
        }
        nonmutating set {
            switch self {
            case .codex: CodexConnection.sessionAPIKey = newValue
            case .claude: ClaudeConnection.sessionAPIKey = newValue
            case .gemini: GeminiConnection.sessionAPIKey = newValue
            case .grok: GrokConnection.sessionAPIKey = newValue
            }
        }
    }

    @MainActor
    func executable(forAPIKey apiKey: String?) throws -> URL {
        switch self {
        case .codex: return try CodexExecutable.resolve()
        case .claude: return try ClaudeConnection.executable()
        case .gemini: return try GeminiConnection.executable(antigravity: apiKey == nil ? nil : false)
        case .grok: return try GrokConnection.executable()
        }
    }

    /// Verify the candidate outside the conversation. Commit the change on the
    /// main actor only once verification succeeds and affected chats are idle.
    @MainActor
    func connect(apiKey: String?, executable: URL, sessions: () -> [Session],
                 configureQueue: (Session) -> Void, status: (String) -> Void) async throws -> String {
        if let apiKey {
            guard !apiKey.isEmpty, apiKey.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else {
                throw CodexConnection.error("Enter the " + keyLabel + " without spaces or line breaks.")
            }
        }
        func affectedChats() throws -> [Session] {
            guard currentKey != apiKey else { return [] }
            let chats = sessions().filter { $0.provider == agent }
            guard chats.allSatisfy({ $0.canChangeAccount }) else {
                throw CodexConnection.error("Finish the active " + title + " task before changing accounts.")
            }
            return chats
        }

        _ = try affectedChats()
        let result: String
        switch (self, apiKey) {
        case (.codex, let key?):
            let probe = CodexConnection()
            defer { probe.stop() }
            try await probe.startWithKey(key, executable: executable, directory: AgentInstructions.runtimeDirectory())
            result = "API key configured in Codex. Access is checked when you send a message."
        case (.codex, nil):
            try await CodexConnection.ensureLocalSignIn(executable: executable, status: status)
            result = "Signed in with ChatGPT."
        case (.claude, let key?):
            try await ClaudeConnection.checkAPIKey(key)
            result = "Anthropic accepted the API key."
        case (.claude, nil):
            try await ClaudeConnection.ensureLocalSignIn(executable: executable, status: status)
            result = "Signed in with Claude Code."
        case (.gemini, let key?):
            guard !GeminiConnection.isAntigravity(executable) else {
                throw CodexConnection.error("API keys require Gemini CLI. Install ‘gemini’ and connect again.")
            }
            try await GeminiConnection.checkAPIKey(key)
            result = "Google accepted the Gemini API key."
        case (.grok, let key?):
            try await GrokConnection.checkAPIKey(key)
            result = "xAI accepted the API key."
        case (.gemini, nil), (.grok, nil):
            result = "Using existing " + title + " sign-in. Access is checked when you send a message."
        }

        try Task.checkCancellation()
        let chats = try affectedChats()
        for chat in chats { chat.stop() }
        currentKey = apiKey
        for chat in chats { configureQueue(chat) }
        return result
    }
}
