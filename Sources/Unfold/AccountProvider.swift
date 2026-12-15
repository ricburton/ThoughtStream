import Foundation

enum AccountProvider: CaseIterable {
    case codex, claude, gemini, grok, ergo, openrouter

    var supportsLocalSignIn: Bool { self != .ergo && self != .openrouter }
    var title: String { agent.label }
    var agent: AgentProvider {
        switch self {
        case .codex: return .codex
        case .claude: return .claude
        case .gemini: return .gemini
        case .grok: return .grok
        case .ergo: return .ergo
        case .openrouter: return .openrouter
        }
    }
    var localLabel: String {
        switch self {
        case .codex: return "Local Codex"
        case .claude: return "Local Claude"
        case .gemini: return "Gemini Sign-in"
        case .grok: return "Grok Sign-in"
        case .ergo: return "Amazon Bedrock"
        case .openrouter: return "OpenRouter"
        }
    }
    var localActionTitle: String {
        switch self {
        case .codex: return "Sign In with ChatGPT"
        case .claude: return "Sign In with Claude"
        case .gemini: return "Sign In with Google"
        case .grok: return "Sign In with Grok"
        case .ergo: return "Connect Amazon Bedrock"
        case .openrouter: return "Connect OpenRouter"
        }
    }
    var keyLabel: String {
        switch self {
        case .codex: return "OpenAI API key"
        case .claude: return "Anthropic API key"
        case .gemini: return "Gemini API key"
        case .grok: return "xAI API key"
        case .ergo: return "Amazon Bedrock API key"
        case .openrouter: return "OpenRouter API key"
        }
    }
    var connectionHint: String {
        switch self {
        case .codex: return "Connect your ChatGPT account or enter an OpenAI API key."
        case .claude: return "Connect your Claude account or enter an Anthropic API key."
        case .gemini: return "Connect your Google account or enter a Google AI Studio API key."
        case .grok: return "Connect your Grok account or enter an xAI API key."
        case .ergo: return "Connect a Bedrock API key with Ergo access in US West (Oregon). AWS bills usage; connecting sends a short test request."
        case .openrouter: return "Sign in through your browser, or connect an API key, to use OpenRouter’s chat models."
        }
    }
    var dashboard: URL {
        switch self {
        case .codex: return URL(string: "https://platform.openai.com/api-keys")!
        case .claude: return URL(string: "https://platform.claude.com/settings/keys")!
        case .gemini: return URL(string: "https://aistudio.google.com/apikey")!
        case .grok: return URL(string: "https://console.x.ai/")!
        case .ergo: return URL(string: "https://us-west-2.console.aws.amazon.com/bedrock/home?region=us-west-2#/api-keys")!
        case .openrouter: return URL(string: "https://openrouter.ai/settings/keys")!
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
            case .ergo: return ErgoConnection.sessionAPIKey
            case .openrouter: return OpenRouterConnection.sessionAPIKey
            }
        }
        nonmutating set {
            switch self {
            case .codex: CodexConnection.sessionAPIKey = newValue
            case .claude: ClaudeConnection.sessionAPIKey = newValue
            case .gemini: GeminiConnection.sessionAPIKey = newValue
            case .grok: GrokConnection.sessionAPIKey = newValue
            case .ergo: ErgoConnection.sessionAPIKey = newValue
            case .openrouter: OpenRouterConnection.sessionAPIKey = newValue
            }
        }
    }

    /// Shown in Accounts when a saved key could not be read at launch.
    @MainActor private static var restoreNotices: [AccountProvider: String] = [:]
    @MainActor var accountNotice: String? {
        get { self == .openrouter ? OpenRouterConnection.accountNotice : Self.restoreNotices[self] }
        nonmutating set {
            if self == .openrouter { OpenRouterConnection.accountNotice = newValue } else { Self.restoreNotices[self] = newValue }
        }
    }
    /// This provider's Keychain item. OpenRouter keeps the item it already had.
    @MainActor var savedKey: OpenRouterCredentialStoring {
        self == .openrouter ? OpenRouterCredentialStore() : SavedAPIKey(provider: self)
    }

    @MainActor
    func executable(forAPIKey apiKey: String? = nil) throws -> URL? {
        switch self {
        case .codex, .ergo: return try CodexExecutable.resolve()
        case .claude: return try ClaudeConnection.executable()
        case .gemini: return try GeminiConnection.executable()
        case .grok: return try GrokConnection.executable()
        // OpenRouter connects directly over HTTPS and does not need a CLI.
        case .openrouter: return nil
        }
    }

    /// Verify the candidate outside the conversation. Commit the change on the
    /// main actor only once verification succeeds and affected chats are idle.
    @MainActor
    func connect(apiKey: String?, executable: URL?, sessions: () -> [Session],
                 configureQueue: (Session) -> Void, status: (String) -> Void,
                 signIn: @escaping (AccountProvider, URL, (String) -> Void) async throws -> Void = ProviderSignIn.run,
                 credentials: OpenRouterCredentialStoring? = nil,
                 verifyOpenRouterKey: ((String) async throws -> Void)? = nil) async throws -> String {
        try Task.checkCancellation()
        if let apiKey {
            guard !apiKey.isEmpty, apiKey.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else {
                throw CodexConnection.error("Enter the " + keyLabel + " without spaces or line breaks.")
            }
        }
        func cli() throws -> URL {
            guard let executable else { throw CodexConnection.error("Install the " + title + " CLI before connecting.") }
            return executable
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
            try await probe.startWithKey(key, executable: cli(), directory: AgentInstructions.runtimeDirectory())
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
        case (.ergo, let key?):
            try await ErgoConnection.checkAPIKey(key)
            result = "Amazon Ergo responded through Bedrock. Your connection is ready."
        case (.ergo, nil):
            throw CodexConnection.error("Connect an Amazon Bedrock API key to use Ergo.")
        case (.openrouter, let key?):
            if let verifyOpenRouterKey { try await verifyOpenRouterKey(key) }
            else { try await OpenRouterConnection.checkAPIKey(key) }
            result = "OpenRouter connected. Choose a model in the sidebar to start chatting."
        case (.openrouter, nil):
            throw CodexConnection.error("Enter an OpenRouter API key to connect your account.")
        case (_, nil):
            try await signIn(self, cli(), status)
            switch self {
            case .codex: result = "Signed in with ChatGPT."
            case .claude: result = "Signed in with Claude Code."
            case .gemini: result = "Signed in with Google."
            case .grok: result = "Signed in with Grok."
            case .ergo, .openrouter: throw CodexConnection.error("This provider requires an API key.")
            }
        }

        try Task.checkCancellation()
        let chats = try affectedChats()
        // Save before replacing an account: a Keychain failure must leave
        // the previous connection and every conversation untouched. Returning
        // to a CLI sign-in forgets the key, so it is not restored at launch.
        if let apiKey { try credentials?.save(apiKey) } else { try credentials?.remove() }
        for chat in chats { chat.stop() }
        currentKey = apiKey
        accountNotice = nil
        if apiKey == nil, self == .gemini || self == .grok { prefersSignIn = true }
        for chat in chats { configureQueue(chat) }
        return result
    }

    @MainActor
    static func restoreSavedKeys() {
        for provider in allCases { provider.restoreSavedKey(using: provider.savedKey) }
    }

    /// Launch restores a key without verifying it or asking for Keychain
    /// access; the provider reports a revoked key when a message is sent.
    @MainActor
    func restoreSavedKey(using credentials: OpenRouterCredentialStoring) {
        do {
            currentKey = try credentials.load()
            accountNotice = nil
        } catch {
            accountNotice = error.localizedDescription
        }
    }

    /// Forget the key on this Mac. A provider with a CLI sign-in returns to it.
    @MainActor
    func disconnect(using credentials: OpenRouterCredentialStoring, sessions: [Session],
                    configureQueue: (Session) -> Void) throws -> String {
        let chats = sessions.filter { $0.provider == agent }
        guard chats.allSatisfy({ $0.canChangeAccount }) else {
            throw CodexConnection.error("Finish the active " + title + " task before disconnecting.")
        }
        try credentials.remove()
        for chat in chats { chat.stop() }
        currentKey = nil
        accountNotice = nil
        for chat in chats { configureQueue(chat) }
        if self == .openrouter { return "OpenRouter disconnected from this Mac. You can revoke its key in your OpenRouter account." }
        return "Removed the " + keyLabel + " from this Mac. Revoke it with the provider to disable it everywhere."
    }
}
