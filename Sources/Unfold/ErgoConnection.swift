import Foundation

/// Direct Amazon Bedrock access through the officially supported Codex harness.
/// https://docs.aws.amazon.com/bedrock/latest/userguide/model-card-amazon-ergo-1-0-coding-tools.html
@MainActor
enum ErgoConnection {
    // The key in use. `AccountProvider` saves it in the Keychain and restores it at launch.
    static var sessionAPIKey: String?
    nonisolated static let region = "us-west-2"
    nonisolated static let providerID = "thoughtstream-ergo"
    nonisolated static let model = "global.amazon.ergo-1.0"
    nonisolated static let baseURL = "https://bedrock-runtime.us-west-2.amazonaws.com/openai/v1"
    nonisolated static let tokenVariable = "AWS_BEARER_TOKEN_BEDROCK"

    nonisolated static var launchArguments: [String] {
        let values = [
            "cli_auth_credentials_store=\"ephemeral\"",
            "model_provider=\"\(providerID)\"",
            "model=\"\(model)\"",
            "model_reasoning_effort=\"max\"",
            "model_context_window=1048568",
            "web_search=\"disabled\"",
            "model_providers.\(providerID)={name=\"Amazon Ergo\",base_url=\"\(baseURL)\",env_key=\"\(tokenVariable)\",wire_api=\"responses\",requires_openai_auth=false,supports_websockets=false}",
            "shell_environment_policy.exclude=[\"AWS_BEARER_TOKEN_BEDROCK\",\"AWS_ACCESS_KEY_ID\",\"AWS_SECRET_ACCESS_KEY\",\"AWS_SESSION_TOKEN\"]"
        ]
        return CodexConnection.privacyArguments + values.flatMap { ["-c", $0] } + ["app-server"]
    }

    nonisolated static func environment(key: String, runtimeRoot: URL, inheriting base: [String: String]) -> [String: String] {
        var result = base
        // No ambient account, custom endpoint, or SQLite location crosses providers.
        for name in result.keys where name.hasPrefix("AWS_") || name.hasPrefix("OPENAI_") || name == "CODEX_API_KEY" || name == "CODEX_SQLITE_HOME" {
            result.removeValue(forKey: name)
        }
        result["CODEX_HOME"] = runtimeRoot.path
        result["AWS_REGION"] = region
        result[tokenVariable] = key
        return result
    }

    static func requireAPIKey(_ key: String?) throws -> String {
        guard let key, !key.isEmpty,
              key.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else {
            throw CodexConnection.error("Connect an Amazon Bedrock API key in Settings to use Ergo.")
        }
        return key
    }

    static func prepareRuntime(at root: URL? = nil) throws -> URL {
        let directory = root ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/UnfoldNative/ErgoCodex", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        return directory
    }

    static func validateConfiguration(_ config: [String: Any]) throws {
        let provider = (config["model_providers"] as? [String: Any])?[providerID] as? [String: Any] ?? [:]
        let shell = config["shell_environment_policy"] as? [String: Any] ?? [:]
        let excluded = shell["exclude"] as? [String] ?? []
        let redirects = ["auth", "aws", "gateway_oauth", "experimental_bearer_token", "http_headers", "env_http_headers", "query_params"]
        guard config["model_provider"] as? String == providerID,
              config["web_search"] as? String == "disabled",
              provider["base_url"] as? String == baseURL,
              provider["env_key"] as? String == tokenVariable,
              provider["wire_api"] as? String == "responses",
              provider["requires_openai_auth"] as? Bool == false,
              excluded.contains(tokenVariable),
              redirects.allSatisfy({ provider[$0] == nil || provider[$0] is NSNull }) else {
            throw CodexConnection.error("The Codex runtime could not confirm Amazon Bedrock's connection settings. Update Codex and reconnect Ergo.")
        }
    }

    /// A small inference verifies model permission and billing, not just key syntax.
    static func checkAPIKey(_ key: String, configuration: URLSessionConfiguration = .ephemeral) async throws {
        let key = try requireAPIKey(key)
        var request = URLRequest(url: URL(string: baseURL + "/responses")!, timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": model, "input": "Reply with the single word OK.",
            "reasoning": ["effort": "low"], "max_output_tokens": 8192, "stream": false, "store": false
        ])
        let session = URLSession(configuration: configuration, delegate: ErgoRedirectBlocker(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: request) }
        catch {
            if Task.isCancelled { throw CancellationError() }
            throw CodexConnection.error("Could not reach Amazon Bedrock to verify Ergo access. Try again.")
        }
        try Task.checkCancellation()
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            switch code {
            case 401, 403: throw CodexConnection.error("Amazon Bedrock rejected this key or its Ergo permissions. Check the key's expiry and model invocation permissions.")
            case 402: throw CodexConnection.error("Amazon Bedrock requires billing setup before you can use Ergo.")
            case 429: throw CodexConnection.error("Amazon Bedrock's Ergo quota is exhausted. Check billing and inference quotas, then try again.")
            default: throw CodexConnection.error("Amazon Bedrock could not verify Ergo access (HTTP \(code)). Check model access and try again.")
            }
        }
        guard let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              value["status"] as? String == "completed",
              let output = value["output"] as? [[String: Any]],
              output.contains(where: { item in
                  (item["content"] as? [[String: Any]] ?? []).contains {
                      $0["type"] as? String == "output_text" && !(($0["text"] as? String ?? "").isEmpty)
                  }
              }) else {
            throw CodexConnection.error("Amazon Bedrock did not complete the Ergo test response. Try connecting again.")
        }
    }
}

private final class ErgoRedirectBlocker: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
