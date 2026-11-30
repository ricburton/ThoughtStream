import SwiftUI

struct AccountsView: View {
    @EnvironmentObject var workspace: Workspace
    @Environment(\.dismiss) var dismiss
    var reconnectingStreamID: UUID? = nil
    var open: (UUID) -> Void
    @State private var provider = Provider.openAI
    @State private var name = ""
    @State private var key = ""
    @State private var models = [String]()
    @State private var model = ""
    @State private var busy = false
    @State private var error: String?
    @State private var removal: Account?

    var body: some View {
        NavigationStack {
            Form {
                if !workspace.library.accounts.isEmpty {
                    Section("Connected accounts") {
                        ForEach(workspace.library.accounts) { account in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(account.name).font(.headline)
                                Text(account.provider.rawValue + " · " + account.model).font(.caption).foregroundStyle(.secondary)
                                Button(reconnectingStreamID == nil ? "New stream" : "Reconnect chat") {
                                    do {
                                        if let reconnectingStreamID {
                                            try workspace.reconnect(reconnectingStreamID, to: account.id)
                                            open(reconnectingStreamID)
                                        } else {
                                            open(try workspace.newStream(for: account))
                                        }
                                    }
                                    catch { self.error = error.localizedDescription }
                                }
                            }.swipeActions {
                                Button("Disconnect", role: .destructive) { removal = account }
                            }
                        }
                    }
                }
                Section {
                    Picker("Provider", selection: $provider) {
                        ForEach(Provider.allCases, id: \.self) { Text($0.rawValue) }
                    }
                    TextField("Account name (optional)", text: $name)
                    SecureField("API key", text: $key)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    PasteButton(payloadType: String.self) { values in
                        if let value = values.first { key = value }
                    }
                    .accessibilityLabel("Paste API key")
                    if !models.isEmpty {
                        Picker("Model", selection: $model) {
                            Text("Choose a model").tag("")
                            ForEach(models, id: \.self) { Text($0) }
                        }
                    }
                    if busy {
                        ProgressView("Checking account")
                    } else if models.isEmpty {
                        Button("Check API key") { verify() }
                            .disabled(cleanKey.isEmpty)
                    } else {
                        Button(reconnectingStreamID == nil ? "Connect and open stream" : "Connect and return to chat") {
                            do {
                                let id = try workspace.connect(name: cleanName, provider: provider, model: model, key: cleanKey,
                                                               to: reconnectingStreamID)
                                key = ""
                                open(id)
                            } catch { self.error = error.localizedDescription }
                        }.disabled(model.isEmpty)
                    }
                } header: { Text("Add an agent account") }
                  footer: { Text("Use a provider API key. It stays in this device’s Keychain. Messages go directly to the selected provider and use its API billing.") }
                  .disabled(busy)
                if let error { Section { Text(error).font(.footnote).foregroundStyle(.red) } }
            }
            .navigationTitle("Agent accounts")
            .toolbar { Button("Done") { dismiss() } }
            .onChange(of: provider) { _, _ in clearVerification() }
            .onChange(of: key) { _, _ in clearVerification() }
            .confirmationDialog("Disconnect \(removal?.name ?? "account")?", isPresented: Binding(
                get: { removal != nil }, set: { if !$0 { removal = nil } }
            )) {
                Button("Remove API key", role: .destructive) {
                    guard let removal else { return }
                    do { try workspace.disconnect(removal) } catch { self.error = error.localizedDescription }
                }
            } message: { Text("Saved conversations stay on this device.") }
        }
    }

    private var cleanName: String {
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return label.isEmpty ? provider.rawValue : label
    }
    private var cleanKey: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func clearVerification() { models = []; model = ""; error = nil }

    private func verify() {
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do { models = try await provider.models(key: cleanKey) }
            catch { self.error = error.localizedDescription }
        }
    }
}
