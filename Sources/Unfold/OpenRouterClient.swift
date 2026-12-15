import Foundation

/// OpenRouter uses the Chat Completions protocol directly; it does not need a CLI.
@MainActor
struct OpenRouterClient {
    static let baseURL = URL(string: "https://openrouter.ai/api/v1")!
    let apiKey: String
    let session: URLSession
    private let redirects = OpenRouterRedirectBlocker()

    nonisolated static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 600
        configuration.timeoutIntervalForResource = 24 * 60 * 60
        configuration.waitsForConnectivity = false
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        return configuration
    }

    static func validateKey(_ key: String) throws {
        guard !key.isEmpty, key.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else {
            throw CodexConnection.error("Enter the OpenRouter API key without spaces or line breaks.")
        }
    }

    static func checkAPIKey(_ key: String, configuration: URLSessionConfiguration) async throws {
        try validateKey(key)
        let result = try await ProviderAPIKeyHTTP.json(url: baseURL.appendingPathComponent("key"), key: key,
            header: "Authorization", bearer: true, provider: "OpenRouter", configuration: configuration)
        guard result["data"] is [String: Any] else {
            throw CodexConnection.error("OpenRouter returned an unreadable account response.")
        }
    }

    static func models(apiKey: String, configuration: URLSessionConfiguration) async throws -> [[String: Any]] {
        try validateKey(apiKey)
        var components = URLComponents(url: baseURL.appendingPathComponent("models"), resolvingAgainstBaseURL: false)!
        // No limit/offset: the documented API returns the complete catalog.
        components.queryItems = [URLQueryItem(name: "output_modalities", value: "text"),
                                 URLQueryItem(name: "endpoints", value: "/api/v1/chat/completions")]
        let result = try await ProviderAPIKeyHTTP.json(url: components.url!, key: apiKey,
            header: "Authorization", bearer: true, provider: "OpenRouter", configuration: configuration)
        guard let models = result["data"] as? [[String: Any]] else {
            throw CodexConnection.error("OpenRouter returned an unreadable model list.")
        }
        let records = modelRecords(models)
        guard !records.isEmpty else { throw CodexConnection.error("OpenRouter returned no chat models. Try refreshing again.") }
        return records
    }

    static func modelRecords(_ models: [[String: Any]]) -> [[String: Any]] {
        var seen = Set<String>()
        return models.compactMap { model -> [String: Any]? in
            guard let id = model["id"] as? String, !id.isEmpty,
                  id.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
                  seen.insert(id).inserted else { return nil }
            let architecture = model["architecture"] as? [String: Any] ?? [:]
            let outputs = architecture["output_modalities"] as? [String]
            if let outputs, !outputs.contains("text") { return nil }
            if let endpoints = model["endpoints"] as? [String], !endpoints.contains("/api/v1/chat/completions") { return nil }
            let inputs = architecture["input_modalities"] as? [String] ?? ["text"]
            let parameters = model["supported_parameters"] as? [String] ?? []
            var record: [String: Any] = ["model": id, "displayName": model["name"] as? String ?? id,
                "supportsTools": parameters.contains("tools"), "supportsImages": inputs.contains("image"),
                "inputModalities": inputs, "outputModalities": outputs ?? ["text"],
                "supported_parameters": parameters]
            if let context = model["context_length"] as? Int { record["contextWindow"] = context }
            if let description = model["description"] as? String { record["description"] = description }
            return record
        }.sorted { ($0["displayName"] as? String ?? "").localizedStandardCompare($1["displayName"] as? String ?? "") == .orderedAscending }
    }

    func chatRequest(model: String, messages: [[String: Any]], tools: [[String: Any]]) throws -> URLRequest {
        try Self.validateKey(apiKey)
        guard !model.isEmpty, model.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else {
            throw CodexConnection.error("Choose an OpenRouter model in the model menu.")
        }
        var request = URLRequest(url: Self.baseURL.appendingPathComponent("chat/completions"))
        request.httpMethod = "POST"
        request.setValue("Bearer " + apiKey, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("ThoughtStream", forHTTPHeaderField: "X-OpenRouter-Title")
        var body: [String: Any] = ["model": model, "messages": messages, "stream": true]
        if !tools.isEmpty { body["tools"] = tools }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    func stream(_ request: URLRequest, onText: (String) -> Void, onReasoning: (String) -> Void) async throws -> OpenRouterReply {
        do {
            let (bytes, response) = try await session.bytes(for: request, delegate: redirects)
            guard let http = response as? HTTPURLResponse else { throw Self.failure(status: 0) }
            guard http.statusCode == 200 else { throw Self.failure(status: http.statusCode) }
            var parser = OpenRouterStreamParser()
            var textRedactor = OpenRouterStreamRedactor(secret: apiKey)
            var reasoningRedactor = OpenRouterStreamRedactor(secret: apiKey)
            for try await line in bytes.lines {
                try Task.checkCancellation()
                let chunk = try parser.consume(line)
                let text = textRedactor.feed(chunk.text), reasoning = reasoningRedactor.feed(chunk.reasoning)
                if !text.isEmpty { onText(text) }
                if !reasoning.isEmpty { onReasoning(reasoning) }
                if parser.isDone { break }
            }
            let tail = try parser.finish()
            let text = textRedactor.feed(tail.text) + textRedactor.finish()
            let reasoning = reasoningRedactor.feed(tail.reasoning) + reasoningRedactor.finish()
            if !text.isEmpty { onText(text) }
            if !reasoning.isEmpty { onReasoning(reasoning) }
            return parser.reply
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            let value = error as NSError
            if value.domain == "ThoughtStream.OpenRouter" { throw value }
            if value.domain == NSURLErrorDomain {
                if value.code == NSURLErrorCancelled { throw CancellationError() }
                throw CodexConnection.error("Could not reach OpenRouter. Check your connection, then try again.")
            }
            throw CodexConnection.error("OpenRouter did not complete this reply. Try again, or choose another model.")
        }
    }

    nonisolated static func failure(status: Int) -> NSError {
        let message: String
        switch status {
        case 401, 403: message = "OpenRouter rejected this API key or model access. Reconnect your account in Settings."
        case 402: message = "OpenRouter needs more credits, or this API key has reached its spending limit. Check your OpenRouter account."
        case 404: message = "This OpenRouter model is unavailable. Refresh the model list and choose another model."
        case 429: message = "OpenRouter reached a rate limit. Wait briefly, then try again."
        case 300..<400: message = "OpenRouter redirected the request. The connection was stopped to protect your API key."
        default: message = "OpenRouter could not answer (HTTP \(status)). Try again, or choose another model."
        }
        return NSError(domain: "ThoughtStream.OpenRouter", code: status, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

private final class OpenRouterRedirectBlocker: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct OpenRouterReply {
    var content = LocalReply()
    var reasoningDetails: [[String: Any]]?

    var message: [String: Any] {
        var message = LocalModelClient.encode(.assistant(content.text, toolCalls: content.toolCalls), for: .openAI)
        if let reasoningDetails { message["reasoning_details"] = reasoningDetails }
        else if !content.reasoning.isEmpty { message["reasoning"] = content.reasoning }
        return message
    }
}

/// The shared parser handles content and tools. Keep OpenRouter's opaque reasoning
/// blocks intact as well, because some models require them with tool results.
struct OpenRouterStreamParser {
    private var parser = LocalStreamParser(kind: .openAI)
    private var details: [[String: Any]] = []
    private var receivedDetails = false
    private var detailedReasoning = ""
    var isDone: Bool { parser.isDone }
    var reply: OpenRouterReply {
        var content = parser.reply
        content.reasoning += detailedReasoning
        return OpenRouterReply(content: content, reasoningDetails: receivedDetails ? details : nil)
    }

    mutating func consume(_ line: String) throws -> (text: String, reasoning: String) {
        let payload = line.trimmingCharacters(in: .whitespaces)
        var detailText = ""
        if payload.hasPrefix("data:"),
           let object = (try? JSONSerialization.jsonObject(with: Data(payload.dropFirst(5).utf8))) as? [String: Any] {
            if let error = object["error"] as? [String: Any] {
                throw OpenRouterClient.failure(status: (error["code"] as? Int) ?? 0)
            }
            if let choice = (object["choices"] as? [[String: Any]])?.first,
               let delta = choice["delta"] as? [String: Any],
               let chunks = delta["reasoning_details"] as? [[String: Any]] {
                receivedDetails = true
                for chunk in chunks { appendReasoning(chunk) }
                if delta["reasoning"] == nil && delta["reasoning_content"] == nil {
                    detailText = chunks.map { ($0["text"] as? String) ?? ($0["summary"] as? String) ?? "" }.joined()
                    detailedReasoning += detailText
                }
            }
        }
        let chunk = try parser.consume(line)
        return (chunk.text, chunk.reasoning + detailText)
    }

    mutating func finish() throws -> (text: String, reasoning: String) { try parser.finish() }

    /// Match the official OpenRouter SDK: type transitions and signatures
    /// delimit logical blocks. Indices can repeat across different blocks.
    private mutating func appendReasoning(_ chunk: [String: Any]) {
        let type = chunk["type"] as? String
        if let index = details.indices.last, details[index]["type"] as? String == type {
            let unsigned = (details[index]["signature"] as? String ?? "").isEmpty
            let field = type == "reasoning.text" && unsigned ? "text" : type == "reasoning.summary" ? "summary" : nil
            if let field {
                details[index][field] = (details[index][field] as? String ?? "") + (chunk[field] as? String ?? "")
                for (key, value) in chunk where key != field && !(value is NSNull) {
                    if details[index][key] == nil || details[index][key] is NSNull { details[index][key] = value }
                }
                return
            }
        }
        // Encrypted data is an opaque complete block, never concatenated.
        details.append(chunk)
    }
}

/// Hold a possible secret prefix between deltas so an echoed key cannot escape
/// redaction just because the server split it across several stream chunks.
struct OpenRouterStreamRedactor {
    let secret: String
    private var pending = ""

    init(secret: String) { self.secret = secret }

    mutating func feed(_ text: String) -> String {
        pending += text
        guard !secret.isEmpty else { return finish() }
        pending = pending.replacingOccurrences(of: secret, with: "[redacted]")
        var hold = 0
        for length in stride(from: min(secret.count - 1, pending.count), through: 1, by: -1) {
            if pending.hasSuffix(secret.prefix(length)) { hold = length; break }
        }
        let result = String(pending.dropLast(hold))
        pending = String(pending.suffix(hold))
        return result
    }

    mutating func finish() -> String {
        defer { pending = "" }
        return pending.replacingOccurrences(of: secret, with: "[redacted]")
    }
}
