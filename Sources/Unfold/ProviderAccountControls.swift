import AppKit

@MainActor
final class ProviderAccountControls: NSObject {
    typealias Connect = (AccountProvider, String?, (String) -> Void) async throws -> String
    typealias Authorize = (AccountProvider, @escaping (String) -> Void) async throws -> String
    typealias Disconnect = (AccountProvider) throws -> String

    private enum Copy {
        static let connectKey = "Connect with API Key"
        static let updateKey = "Update API Key"
    }

    let provider: AccountProvider
    let status: NSTextField
    let keyField = NSSecureTextField()
    let connectLocal: NSButton
    let getKey = ThemedButton(title: "Get API Key…", target: nil, action: nil)
    let connectKey = ThemedButton(title: Copy.connectKey, target: nil, action: nil)
    let connectBrowser = ThemedButton(title: "Sign in with OpenRouter…", target: nil, action: nil)
    let disconnectAccount = ThemedButton(title: "Disconnect", target: nil, action: nil)
    let cancelConnection = ThemedButton(title: "Cancel", target: nil, action: nil)
    private let connect: Connect
    private let authorize: Authorize?
    private let disconnect: Disconnect?
    private var task: Task<Void, Never>?

    static func all(authorize: Authorize? = nil, disconnect: Disconnect? = nil,
                    connect: @escaping Connect) -> [ProviderAccountControls] {
        AccountProvider.allCases.map { ProviderAccountControls(provider: $0, authorize: authorize, disconnect: disconnect, connect: connect) }
    }

    private init(provider: AccountProvider, authorize: Authorize?, disconnect: Disconnect?, connect: @escaping Connect) {
        self.provider = provider
        self.connect = connect
        self.authorize = authorize
        self.disconnect = disconnect
        connectLocal = ThemedButton(title: provider.localActionTitle, target: nil, action: nil)
        let hint = provider.accountNotice ?? (provider.currentKey == nil ? provider.connectionHint
            : provider == .openrouter ? "OpenRouter connected." : "Connected with your " + provider.keyLabel + ".")
        status = NSTextField(wrappingLabelWithString: hint)
        super.init()
        status.font = Typography.caption
        status.textColor = FeedPalette.muted
        status.isSelectable = true
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        keyField.placeholderString = "Enter " + provider.keyLabel
        keyField.setAccessibilityLabel(provider.keyLabel)
        for button in [connectLocal, connectKey, getKey, connectBrowser, disconnectAccount, cancelConnection] {
            button.target = self
            button.font = Typography.interface
            button.bezelStyle = .rounded
            button.setContentHuggingPriority(.required, for: .horizontal)
        }
        keyField.target = self
        keyField.action = #selector(useAPIKey)
        connectKey.action = #selector(useAPIKey)
        connectLocal.action = #selector(useLocal)
        connectLocal.isHidden = !provider.supportsLocalSignIn
        getKey.action = #selector(openDashboard)
        connectBrowser.action = #selector(useBrowser)
        disconnectAccount.action = #selector(disconnectSelected)
        cancelConnection.action = #selector(cancelSelected)
        connectBrowser.isHidden = provider != .openrouter
        if provider != .openrouter { disconnectAccount.title = "Remove Key" }
        cancelConnection.isHidden = true
        refreshButtons()
    }

    private func refreshButtons() {
        connectKey.title = provider.currentKey == nil ? Copy.connectKey : Copy.updateKey
        connectBrowser.isEnabled = task == nil && authorize != nil
        disconnectAccount.isEnabled = task == nil && disconnect != nil && provider.currentKey != nil
        // OpenRouter's row always shows Disconnect; other providers offer removal once a key is connected.
        if provider != .openrouter { disconnectAccount.isHidden = provider.currentKey == nil }
        connectBrowser.title = provider.currentKey == nil ? "Sign in with OpenRouter…" : "Change OpenRouter Account…"
    }

    @objc private func openDashboard() { NSWorkspace.shared.open(provider.dashboard) }
    @objc private func useLocal() {
        guard provider.supportsLocalSignIn else { return }
        if let task { task.cancel() }
        else { begin(key: nil) }
    }
    @objc private func useAPIKey() {
        let key = keyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { keyField.window?.makeFirstResponder(keyField); return }
        keyField.stringValue = ""
        begin(key: key)
    }

    func cancel() { task?.cancel() }
    @objc private func cancelSelected() { cancel() }

    @objc private func useBrowser() {
        guard provider == .openrouter, let authorize else { return }
        begin { try await authorize(self.provider, $0) }
    }

    @objc private func disconnectSelected() {
        guard task == nil, let disconnect else { return }
        do { status.stringValue = try disconnect(provider) }
        catch { status.stringValue = error.localizedDescription }
        refreshButtons()
    }

    private func begin(key: String?) {
        begin(isSignIn: key == nil) { try await self.connect(self.provider, key, $0) }
    }

    private func begin(isSignIn: Bool = false, _ operation: @escaping (@escaping (String) -> Void) async throws -> String) {
        guard task == nil else { return }
        connectLocal.isEnabled = isSignIn
        if isSignIn { connectLocal.title = "Cancel Sign-in" }
        connectKey.isEnabled = false
        connectBrowser.isEnabled = false
        disconnectAccount.isEnabled = false
        getKey.isEnabled = false
        cancelConnection.isHidden = provider != .openrouter
        keyField.isEnabled = false
        status.stringValue = "Connecting…"
        task = Task {
            defer {
                task = nil
                connectLocal.title = provider.localActionTitle
                connectLocal.isEnabled = true
                connectKey.isEnabled = true
                getKey.isEnabled = true
                keyField.isEnabled = true
                cancelConnection.isHidden = true
                refreshButtons()
            }
            do { status.stringValue = try await operation { self.status.stringValue = $0 } }
            catch is CancellationError { status.stringValue = "Connection cancelled." }
            catch { status.stringValue = error.localizedDescription }
        }
    }
}
