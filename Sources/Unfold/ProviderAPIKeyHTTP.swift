import Foundation

/// Metadata-only key checks. Credentials never enter URLs, response errors, or redirects.
@MainActor
enum ProviderAPIKeyHTTP {
    static func json(url: URL, key: String, header: String, bearer: Bool = false,
                     provider: String, configuration: URLSessionConfiguration) async throws -> [String: Any] {
        guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !key.contains(where: { $0.isNewline || $0.asciiValue == 0 }) else {
            throw CodexConnection.error("Enter a valid \(provider) API key.")
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue(bearer ? "Bearer " + key : key, forHTTPHeaderField: header)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let session = URLSession(configuration: configuration, delegate: ProviderKeyRedirectBlocker(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: request) }
        catch {
            if Task.isCancelled { throw CancellationError() }
            throw CodexConnection.error("Could not reach \(provider) to check this API key. Try again.")
        }
        guard let http = response as? HTTPURLResponse else {
            throw CodexConnection.error("No response from \(provider).")
        }
        switch http.statusCode {
        case 200: break
        case 400, 401, 403:
            throw CodexConnection.error("\(provider) rejected this API key. Check the key and its permissions.")
        default:
            throw CodexConnection.error("\(provider) key check returned HTTP \(http.statusCode).")
        }
        guard let value = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw CodexConnection.error("\(provider) returned an unreadable model list.")
        }
        return value
    }

    nonisolated static func redacting(_ value: Any, key: String?) -> Any {
        guard let key, !key.isEmpty else { return value }
        if let string = value as? String { return string.replacingOccurrences(of: key, with: "[redacted]") }
        if let array = value as? [Any] { return array.map { redacting($0, key: key) } }
        if let object = value as? [String: Any] {
            return object.reduce(into: [String: Any]()) { result, entry in
                result[entry.key.replacingOccurrences(of: key, with: "[redacted]")] = redacting(entry.value, key: key)
            }
        }
        return value
    }
}

private final class ProviderKeyRedirectBlocker: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
