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
    var localActionTitle: String {
        switch self {
        case .codex: return "Sign In with ChatGPT"
        case .claude: return "Sign In with Claude"
        case .gemini: return "Sign In with Google"
        case .grok: return "Sign In with Grok"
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
        case .codex: return "Connect your ChatGPT account or enter an OpenAI API key."
        case .claude: return "Connect your Claude account or enter an Anthropic API key."
        case .gemini: return "Connect your Google account or enter a Google AI Studio API key."
        case .grok: return "Connect your Grok account or enter an xAI API key."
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

    // An interactive login remains the chosen CLI route after relaunch, even
    // if the user's shell or CLI files supply another authentication method.
    private var signInPreferenceKey: String { "thoughtstream.accounts.\(agent.rawValue).useSignIn" }
    var prefersSignIn: Bool {
        get { UserDefaults.standard.bool(forKey: signInPreferenceKey) }
        nonmutating set { UserDefaults.standard.set(newValue, forKey: signInPreferenceKey) }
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
    func executable() throws -> URL {
        switch self {
        case .codex: return try CodexExecutable.resolve()
        case .claude: return try ClaudeConnection.executable()
        case .gemini: return try GeminiConnection.executable()
        case .grok: return try GrokConnection.executable()
        }
    }

    /// Verify the candidate outside the conversation. Commit the change on the
    /// main actor only once verification succeeds and affected chats are idle.
    @MainActor
    func connect(apiKey: String?, executable: URL, sessions: () -> [Session],
                 configureQueue: (Session) -> Void, status: (String) -> Void,
                 signIn: @escaping (AccountProvider, URL, (String) -> Void) async throws -> Void = ProviderSignIn.run) async throws -> String {
        try Task.checkCancellation()
        if let apiKey {
            guard !apiKey.isEmpty, apiKey.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else {
                throw CodexConnection.error("Enter the " + keyLabel + " without spaces or line breaks.")
            }
        }
        func affectedChats() throws -> [Session] {
            // An interactive login can replace a CLI account even when no key is set.
            guard apiKey == nil || currentKey != apiKey else { return [] }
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
        case (.claude, let key?):
            try await ClaudeConnection.checkAPIKey(key)
            result = "Anthropic accepted the API key."
        case (.gemini, let key?):
            try await GeminiConnection.checkAPIKey(key)
            result = "Google accepted the Gemini API key."
        case (.grok, let key?):
            try await GrokConnection.checkAPIKey(key)
            result = "xAI accepted the API key."
        case (_, nil):
            try await signIn(self, executable, status)
            switch self {
            case .codex: result = "Signed in with ChatGPT."
            case .claude: result = "Signed in with Claude Code."
            case .gemini: result = "Signed in with Google."
            case .grok: result = "Signed in with Grok."
            }
        }

        try Task.checkCancellation()
        let chats = try affectedChats()
        for chat in chats { chat.stop() }
        currentKey = apiKey
        if apiKey == nil, self == .gemini || self == .grok { prefersSignIn = true }
        for chat in chats { configureQueue(chat) }
        return result
    }
}
