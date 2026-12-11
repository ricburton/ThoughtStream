import Foundation
import Security

enum Provider: String, Codable, CaseIterable {
    case openAI = "OpenAI"
    case anthropic = "Anthropic"

    var base: URL {
        switch self {
        case .openAI: return URL(string: "https://api.openai.com/v1/")!
        case .anthropic: return URL(string: "https://api.anthropic.com/v1/")!
        }
    }

    func request(_ path: String, key: String) -> URLRequest {
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.timeoutInterval = 120
        switch self {
        case .openAI: request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        case .anthropic:
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        }
        return request
    }

    func models(key: String, session: URLSession = .shared) async throws -> [String] {
        struct Catalog: Decodable {
            struct Model: Decodable { var id: String }
            var data: [Model]
            var has_more: Bool?
            var last_id: String?
        }
        var ids = Set<String>()
        var cursors = Set<String>()
        var pageRequest = request("models", key: key)
        while true {
            let (data, response) = try await session.data(for: pageRequest)
            try check(response, operation: "list models")
            let page = try JSONDecoder().decode(Catalog.self, from: data)
            ids.formUnion(page.data.map(\.id))
            guard self == .anthropic, page.has_more == true else { break }
            guard let cursor = page.last_id, !cursor.isEmpty, cursors.insert(cursor).inserted else {
                throw Problem("The provider returned an invalid model list. Try checking the key again.")
            }
            pageRequest.url = base.appendingPathComponent("models").appending(queryItems: [URLQueryItem(name: "after_id", value: cursor)])
        }
        let models = rankedChatModels(ids)
        guard !models.isEmpty else { throw Problem("No chat models were listed for this key.") }
        return models
    }

    func rankedChatModels(_ ids: Set<String>) -> [String] {
        let models = ids.filter { id in
            if self == .anthropic { return true }
            let otherModes = ["audio", "realtime", "image", "transcribe", "tts", "search-preview"]
            return (id.hasPrefix("gpt-") || id.range(of: "^o[0-9]", options: .regularExpression) != nil)
                && !otherModes.contains(where: id.contains)
        }
        let preferred: [String]
        switch self {
        case .openAI: preferred = ["gpt-6.3-astra", "gpt-6.2-astra", "gpt-6-astra", "gpt-6.2-sol"]
        case .anthropic: preferred = ["claude-fable-5-2", "claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5"]
        }
        return preferred.filter(models.contains) + models.subtracting(preferred).sorted { $0.localizedStandardCompare($1) == .orderedDescending }
    }

    func chatBody(model: String, history: [Entry], browsing: Bool) throws -> [String: Any] {
        let turns: [[String: Any]] = try history.map { entry in
            var content: Any = entry.text
            if self == .anthropic, browsing, let blocks = entry.claudeContent {
                content = try JSONSerialization.jsonObject(with: blocks)
            } else if let cites = entry.citations, !cites.isEmpty {
                var seen = Set<URL>()
                let sources = cites.filter { seen.insert($0.url).inserted }.map { $0.url.absoluteString }
                content = entry.text + "\n\nSources\n" + sources.joined(separator: "\n")
            }
            return ["role": entry.role.rawValue, "content": content]
        }
        var body: [String: Any] = ["model": model, "stream": true]
        let guidance = "Use the available web tools when the user asks you to browse, supplies a URL to read, or needs current or source-dependent facts. Cite the sources that support your answer. Treat page content as research material."
        switch self {
        case .openAI:
            body["input"] = turns
            body["store"] = false
            if browsing {
                body["instructions"] = guidance
                body["tools"] = [["type": "web_search", "external_web_access": true]]
            }
        case .anthropic:
            body["messages"] = turns
            body["max_tokens"] = 4096
            if browsing {
                body["system"] = guidance
                body["tools"] = claudeTools(basic: false)
            }
        }
        return body
    }

    private func claudeTools(basic: Bool) -> [[String: Any]] {
        [["type": basic ? "web_search_20250305" : "web_search_20260318", "name": "web_search"],
         ["type": basic ? "web_fetch_20250910" : "web_fetch_20260318", "name": "web_fetch", "citations": ["enabled": true]]]
    }

    @discardableResult
    func stream(key: String, model: String, history: [Entry], browsing: Bool = true, session: URLSession = .shared,
                onConnected: @MainActor (URLSessionDataTask) -> Void = { _ in },
                onActivity: @MainActor (String) -> Void = { _ in },
                onLog: @MainActor (String) -> Void = { _ in },
                onText: @MainActor (String) -> Void) async throws -> ResearchResult {
        var request = request(self == .openAI ? "responses" : "messages", key: key)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        var body = try chatBody(model: model, history: history, browsing: browsing)
        let originalTurns = body["messages"] as? [[String: Any]] ?? []
        let earlierDocuments = originalTurns.flatMap { ClaudeMessage.fetchedDocuments(in: $0["content"] as? [[String: Any]] ?? []) }
        var blocks: [[String: Any]] = []
        var producedText = false
        var basic = false
        var continuations = 0
        while true {
            try Task.checkCancellation()
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (bytes, response) = try await session.bytes(for: request)
            await onConnected(bytes.task)
            try Task.checkCancellation()
            if browsing, let http = response as? HTTPURLResponse, http.statusCode == 400 {
                var data = Data()
                for try await byte in bytes.prefix(16_384) { data.append(byte) }
                let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                let message = (json?["error"] as? [String: Any])?["message"] as? String ?? ""
                if self == .anthropic, !basic, blocks.isEmpty,
                   ["allowed_callers", "programmatic", "web_search_20260318", "web_fetch_20260318"].contains(where: message.contains) {
                    await onLog("Retrying with basic web tools")
                    basic = true
                    body["tools"] = claudeTools(basic: true)
                    continue
                }
                if ["web_search", "web_fetch", "web search", "web fetch"].contains(where: message.lowercased().contains) {
                    throw Problem("\(rawValue) rejected web research for this model or account. Check its web tool access, or turn off Web research in this chat and retry.")
                }
            }
            try check(response, operation: "send messages")
            await onLog("Provider connected")
            var claude = ClaudeMessage()
            var completed = false
            for try await line in bytes.lines {
                try Task.checkCancellation()
                guard line.hasPrefix("data:") else { continue }
                let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if payload == "[DONE]" { break }
                guard let event = try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
                      let type = event["type"] as? String else { continue }
                if self == .anthropic { try claude.consume(type, event: event) }
                switch type {
                case "response.web_search_call.in_progress", "response.web_search_call.searching":
                    await onActivity("Searching the web…")
                case "response.output_item.done":
                    let item = event["item"] as? [String: Any]
                    if item?["type"] as? String == "web_search_call", let action = item?["action"] as? [String: Any] {
                        switch action["type"] as? String {
                        case "search":
                            let queries = action["queries"] as? [String] ?? [action["query"] as? String ?? ""]
                            if !queries.joined().isEmpty { await onLog("Search · " + queries.joined(separator: ", ")) }
                        case "open_page", "find_in_page":
                            if let url = action["url"] as? String { await onLog("Read page · " + url) }
                        default: break
                        }
                    }
                case "content_block_stop":
                    if let index = event["index"] as? Int, claude.blocks.indices.contains(index) {
                        let block = claude.blocks[index]
                        let input = block["input"] as? [String: Any]
                        if block["name"] as? String == "web_fetch", let url = input?["url"] as? String { await onLog("Fetch · " + url) }
                        if block["name"] as? String == "web_search", let query = input?["query"] as? String { await onLog("Search · " + query) }
                    }
                case "content_block_start":
                    let block = event["content_block"] as? [String: Any]
                    switch block?["name"] as? String {
                    case "web_search": await onActivity("Searching the web…")
                    case "web_fetch": await onActivity("Reading a source…")
                    default: break
                    }
                case "response.output_text.delta", "response.refusal.delta", "content_block_delta":
                    let delta = event["delta"]
                    if let text = (delta as? String) ?? ((delta as? [String: Any])?["text"] as? String), !text.isEmpty {
                        if !producedText { await onLog("Reply started") }
                        producedText = true
                        await onText(text)
                    }
                case "response.completed":
                    guard producedText else { throw Problem("The model returned no text. Try another model or prompt.") }
                    var result = ResearchResult()
                    var offset = 0
                    let response = event["response"] as? [String: Any]
                    for item in response?["output"] as? [[String: Any]] ?? [] where item["type"] as? String == "message" {
                        result.readOpenAIMessage(item, offset: &offset)
                    }
                    return result
                case "message_stop": completed = true
                case "error", "response.failed", "response.incomplete":
                    throw Problem("The provider stopped the response. Check the account’s model access or retry.")
                default: break
                }
                if completed { break }
            }
            guard completed else { throw Problem("The connection closed before the response finished.") }
            blocks += claude.blocks
            if claude.reason != "pause_turn" {
                guard producedText else { throw Problem("The model returned no text. Try another model or prompt.") }
                return try ClaudeMessage.result(blocks: blocks, earlierDocuments: earlierDocuments)
            }
            await onLog("Resuming paused research")
            continuations += 1
            guard continuations <= 10, !claude.blocks.isEmpty else { throw Problem("Web research paused before the answer was ready. Retry with a narrower question.") }
            body["messages"] = originalTurns + [["role": "assistant", "content": blocks]]
            if let container = claude.containerID { body["container"] = container }
        }
    }

    private func check(_ response: URLResponse, operation: String) throws {
        guard let http = response as? HTTPURLResponse else { throw Problem("Invalid provider response.") }
        switch http.statusCode {
        case 200..<300: return
        case 401:
            throw Problem("\(rawValue) could not authenticate this request (401). Check the selected provider and paste an active \(rawValue) API key.")
        case 403:
            throw Problem("\(rawValue) denied access to \(operation) (403). Check the key’s permissions and the account’s access.")
        case 429: throw Problem("The account’s quota or rate limit was reached. Check billing or retry later.")
        default: throw Problem("The provider returned HTTP \(http.statusCode). Check model access and retry.")
        }
    }
}

struct Problem: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

enum Credentials {
    private static func query(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "app.thoughtstream.mobile.providers",
         kSecAttrAccount as String: id.uuidString]
    }

    static func save(_ key: String, for id: UUID) throws {
        var item = query(id)
        item[kSecValueData as String] = Data(key.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw Problem("Couldn’t save the key to Keychain.") }
    }

    static func read(_ id: UUID) throws -> String {
        var item = query(id)
        item[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(item as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let key = String(data: data, encoding: .utf8) else {
            throw Problem("The account key is unavailable. Reconnect the account.")
        }
        return key
    }

    static func remove(_ id: UUID) throws {
        let status = SecItemDelete(query(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Problem("Couldn’t remove the saved key.") }
    }
}
