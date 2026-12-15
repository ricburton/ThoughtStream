import Foundation
import Security

@MainActor
protocol OpenRouterCredentialStoring {
    func load() throws -> String?
    func save(_ key: String) throws
    func remove() throws
}

/// The credential remains in the macOS Keychain. Nothing is copied into
/// preferences, the conversation store, or a synchronized keychain item.
@MainActor
struct OpenRouterCredentialStore: OpenRouterCredentialStoring {
    static let service = "app.unfold.native.openrouter"
    static let account = "default"
    private let operations: OpenRouterKeychainOperations
    private let itemService: String
    private let itemAccount: String
    private let itemLabel: String

    init(operations: OpenRouterKeychainOperations? = nil) {
        self.init(service: Self.service, account: Self.account, label: "ThoughtStream OpenRouter account", operations: operations)
    }

    /// The same storage rules for another credential; see `SavedAPIKey`.
    init(service: String, account: String, label: String, operations: OpenRouterKeychainOperations? = nil) {
        self.operations = operations ?? .system
        itemService = service
        itemAccount = account
        itemLabel = label
    }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: itemService,
         kSecAttrAccount as String: itemAccount,
         kSecAttrSynchronizable as String: false]
    }

    func load() throws -> String? {
        var request = query
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        request[kSecReturnData as String] = true
        // Startup must never open an authentication dialog. If access needs
        // interaction, the caller can present a reconnect action in Settings.
        request[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        let (status, result) = operations.copyMatching(request)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw OpenRouterCredentialStoreError.keychain(.load, status) }
        guard let data = result as? Data, let key = String(data: data, encoding: .utf8), Self.isValid(key) else {
            throw OpenRouterCredentialStoreError.unreadableCredential
        }
        return key
    }

    func save(_ key: String) throws {
        guard Self.isValid(key) else { throw OpenRouterCredentialStoreError.invalidCredential }
        let value: [String: Any] = [kSecValueData as String: Data(key.utf8)]
        let status = operations.update(query, value)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw OpenRouterCredentialStoreError.keychain(.save, status) }
        var item = query
        item[kSecValueData as String] = Data(key.utf8)
        item[kSecAttrLabel as String] = itemLabel
        let added = operations.add(item)
        if added == errSecSuccess { return }
        if added == errSecDuplicateItem {
            // Another process may have created the same item between the
            // update and add. Update in place; never delete the prior key.
            let updated = operations.update(query, value)
            guard updated == errSecSuccess else { throw OpenRouterCredentialStoreError.keychain(.save, updated) }
            return
        }
        throw OpenRouterCredentialStoreError.keychain(.save, added)
    }

    func remove() throws {
        let status = operations.delete(query)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw OpenRouterCredentialStoreError.keychain(.remove, status)
        }
    }

    private static func isValid(_ key: String) -> Bool {
        !key.isEmpty && key.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
    }
}

/// Injected by tests so credential coverage never reads or changes the user's
/// real Keychain, even when run as the signed application.
@MainActor
struct OpenRouterKeychainOperations {
    var copyMatching: ([String: Any]) -> (OSStatus, Any?)
    var add: ([String: Any]) -> OSStatus
    var update: ([String: Any], [String: Any]) -> OSStatus
    var delete: ([String: Any]) -> OSStatus

    static let system = OpenRouterKeychainOperations(
        copyMatching: { query in
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            return (status, result)
        },
        add: { SecItemAdd($0 as CFDictionary, nil) },
        update: { SecItemUpdate($0 as CFDictionary, $1 as CFDictionary) },
        delete: { SecItemDelete($0 as CFDictionary) }
    )
}

enum OpenRouterCredentialStoreError: LocalizedError, Equatable {
    enum Operation: String { case load, save, remove }
    case invalidCredential
    case unreadableCredential
    case keychain(Operation, OSStatus)

    var errorDescription: String? {
        description(for: "OpenRouter connection", entering: "an OpenRouter API key", in: "Settings → Accounts")
    }

    /// The same explanation for any saved credential, such as "xAI API key".
    func description(for item: String, entering key: String, in settings: String) -> String {
        switch self {
        case .invalidCredential:
            return "Enter \(key) without spaces or line breaks."
        case .unreadableCredential:
            return "The saved \(item) could not be read. Reconnect in \(settings)."
        case .keychain(let operation, let status):
            let action: String
            switch operation {
            case .load: action = "read the saved"
            case .save: action = "save your"
            case .remove: action = "remove the saved"
            }
            let explanation: String
            switch status {
            case errSecInteractionNotAllowed, errSecAuthFailed, errSecUserCanceled:
                explanation = "Unlock your login keychain and reconnect in \(settings)."
            case errSecNotAvailable:
                explanation = "The macOS Keychain is unavailable. Try again when it is available."
            default:
                explanation = "Keychain returned error \(status). Try again in \(settings)."
            }
            return "Couldn’t \(action) \(item) in Keychain. \(explanation)"
        }
    }
}
