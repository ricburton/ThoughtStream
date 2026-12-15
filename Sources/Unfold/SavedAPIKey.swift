import Foundation

/// A provider or model-server API key kept in this Mac's Keychain. It follows
/// OpenRouter's item rules, with failures worded for the key they concern.
@MainActor
struct SavedAPIKey: OpenRouterCredentialStoring {
    private let store: OpenRouterCredentialStore
    private let item: String
    private let settings: String

    init(provider: AccountProvider, operations: OpenRouterKeychainOperations? = nil) {
        item = provider.keyLabel
        settings = "Settings → Accounts"
        store = OpenRouterCredentialStore(service: "app.unfold.native." + provider.agent.rawValue,
                                          account: OpenRouterCredentialStore.account,
                                          label: "ThoughtStream " + provider.keyLabel, operations: operations)
    }

    /// One item per complete server address, matching `LocalEndpointCredentials`.
    init(server: LocalRuntime, operations: OpenRouterKeychainOperations? = nil) {
        item = "API key for " + server.name
        settings = "Settings → Local Models"
        store = OpenRouterCredentialStore(service: "app.unfold.native.endpoint", account: server.baseURL.absoluteString,
                                          label: "ThoughtStream API key for " + server.name, operations: operations)
    }

    func load() throws -> String? { try worded { try store.load() } }
    func save(_ key: String) throws { try worded { try store.save(key) } }
    func remove() throws { try worded { try store.remove() } }

    private func worded<Value>(_ operation: () throws -> Value) throws -> Value {
        do { return try operation() }
        catch let error as OpenRouterCredentialStoreError {
            throw CodexConnection.error(error.description(for: item, entering: "the " + item, in: settings))
        }
    }
}
