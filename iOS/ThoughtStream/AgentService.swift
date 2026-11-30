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
        let (data, response) = try await session.data(for: request("models", key: key))
        try check(response, operation: "list models")
        struct Catalog: Decodable {
            struct Model: Decodable { var id: String }
            var data: [Model]
        }
        let ids = try JSONDecoder().decode(Catalog.self, from: data).data.map(\.id)
        let models = ids.filter { id in
            if self == .anthropic { return true }
            let otherModes = ["audio", "realtime", "image", "transcribe", "tts", "search-preview"]
            return (id.hasPrefix("gpt-") || id.range(of: "^o[0-9]", options: .regularExpression) != nil)
                && !otherModes.contains(where: id.contains)
        }
        guard !models.isEmpty else { throw Problem("No chat models were listed for this key.") }
        return models.sorted { $0.localizedStandardCompare($1) == .orderedDescending }
    }

    func stream(key: String, model: String, history: [Entry], session: URLSession = .shared, onText: @MainActor (String) -> Void) async throws {
        var request = request(self == .openAI ? "responses" : "messages", key: key)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let turns = history.map { ["role": $0.role.rawValue, "content": $0.text] }
        var body: [String: Any] = ["model": model, "stream": true]
        switch self {
        case .openAI:
            body["input"] = turns
            body["store"] = false
        case .anthropic:
            body["messages"] = turns
            body["max_tokens"] = 4096
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (bytes, response) = try await session.bytes(for: request)
        try check(response, operation: "send messages")
        var producedText = false
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let event = try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
                  let type = event["type"] as? String else { continue }
            switch type {
            case "response.output_text.delta", "response.refusal.delta", "content_block_delta":
                let delta = event["delta"]
                if let text = (delta as? String) ?? ((delta as? [String: Any])?["text"] as? String), !text.isEmpty {
                    producedText = true
                    await onText(text)
                }
            case "response.completed", "message_stop":
                guard producedText else { throw Problem("The model returned no text. Try another model or prompt.") }
                return
            case "error", "response.failed", "response.incomplete":
                throw Problem("The provider stopped the response. Check the account’s model access or retry.")
            default: continue
            }
        }
        throw Problem("The connection closed before the response finished.")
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
