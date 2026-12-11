import Foundation

@MainActor
enum GeminiModelDiscovery {
    static func models(executable: URL) async throws -> [[String: Any]] {
        let antigravity = GeminiConnection.isAntigravity(executable)
        let googleSignIn = AccountProvider.gemini.prefersSignIn
        let environment = GeminiConnection.subprocessEnvironment(from: ProcessInfo.processInfo.environment,
                                                                 executable: executable, googleSignIn: googleSignIn)
        func metadata(_ arguments: [String]) async throws -> ProviderMetadataCommand.Output {
            try await ProviderMetadataCommand(timeout: 30).run(executable: executable, arguments: arguments,
                                                               environment: environment, operation: "Gemini model lookup")
        }

        let arguments: [String]
        if antigravity {
            // Global settings precede the subcommand. An explicit sign-in
            // overrides a BYOK provider saved in the user's CLI preferences.
            arguments = googleSignIn ? ["--settings", "{\"modelProvider\":\"\"}", "models"] : ["models"]
        } else {
            // Older Gemini CLIs treat unknown positional commands as chat
            // prompts. Only run the list once the installed CLI identifies it.
            let help = try await metadata(["models", "list", "--help"])
            let helpLines = String(decoding: help.data, as: UTF8.self).components(separatedBy: .newlines)
            guard help.status == 0, helpLines.contains(where: { $0.trimmingCharacters(in: .whitespaces) == "gemini models list" }) else {
                throw CodexConnection.error("This Gemini CLI does not support listing models. Update Gemini CLI to refresh your model list.")
            }
            arguments = ["models", "list", "-o", "json"]
        }

        let output = try await metadata(arguments)
        guard output.status == 0 else {
            throw CodexConnection.error("Gemini could not list models. Check your connection in Settings and try again.")
        }
        let records = antigravity ? antigravityModels(output.data) : try legacyModels(output.data)
        guard !records.isEmpty else {
            throw CodexConnection.error("Gemini returned no selectable models. Check your account and try again.")
        }
        return records
    }

    private static func antigravityModels(_ data: Data) -> [[String: Any]] {
        // agy emits TSV model records alongside progress messages. Keep every
        // distinct selectable slug, including effort variants and future models.
        var seen = Set<String>()
        return String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            guard fields.count == 2 else { return nil }
            return record(id: String(fields[0]), name: String(fields[1]), seen: &seen)
        }
    }

    private static func legacyModels(_ data: Data) throws -> [[String: Any]] {
        guard let entries = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
            throw CodexConnection.error("Gemini CLI returned an unreadable model list.")
        }
        var seen = Set<String>()
        return entries.compactMap { entry in
            guard let id = entry["modelId"] as? String ?? entry["id"] as? String else { return nil }
            return record(id: id, name: entry["displayName"] as? String ?? entry["name"] as? String, seen: &seen)
        }
    }

    private static func record(id: String, name: String?, seen: inout Set<String>) -> [String: Any]? {
        guard !id.isEmpty, id.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              seen.insert(id).inserted else { return nil }
        let label = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        return ["model": id, "displayName": label.flatMap { $0.isEmpty ? nil : $0 } ?? id]
    }
}
