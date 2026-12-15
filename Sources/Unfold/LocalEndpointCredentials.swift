import Foundation

/// The keys in use, scoped to a complete normalized server address. Keys never
/// become part of a runtime, model record, URL, or saved preference; the app's
/// `LocalModelRegistry` keeps them in the Keychain between launches.
final class LocalEndpointCredentials: @unchecked Sendable {
    static let shared = LocalEndpointCredentials()
    private let lock = NSLock()
    private var keys: [String: String] = [:]

    func key(for runtime: LocalRuntime) -> String? {
        lock.lock(); defer { lock.unlock() }
        return keys[runtime.baseURL.absoluteString]
    }

    func set(_ value: String?, for runtime: LocalRuntime) throws {
        let key = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard runtime.isCustomEndpoint else {
            throw LocalModelClient.error("API keys can be added to custom OpenAI-compatible servers.")
        }
        guard ["http", "https"].contains(runtime.baseURL.scheme ?? ""), runtime.baseURL.user == nil,
              runtime.baseURL.password == nil, runtime.baseURL.query == nil, runtime.baseURL.fragment == nil else {
            throw LocalModelClient.error("Use an HTTP or HTTPS server address without credentials, a query, or a fragment.")
        }
        guard key.isEmpty || runtime.baseURL.scheme == "https" || runtime.isLoopback else {
            throw LocalModelClient.error("Use an HTTPS server address when adding an API key. HTTP is allowed only on this Mac.")
        }
        guard !key.contains(where: { $0.isNewline || $0.asciiValue.map { $0 < 32 || $0 == 127 } == true }) else {
            throw LocalModelClient.error("Enter an API key without control characters.")
        }
        lock.lock(); defer { lock.unlock() }
        keys[runtime.baseURL.absoluteString] = key.isEmpty ? nil : key
    }

    func remove(_ runtime: LocalRuntime) {
        lock.lock(); defer { lock.unlock() }
        keys.removeValue(forKey: runtime.baseURL.absoluteString)
    }
}

/// URLSession's redirect callback is per request, so a shared session never
/// borrows another endpoint's authorization or forwards a key to another origin.
final class LocalEndpointRedirectPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let source: URL
    private let apiKey: String

    init(source: URL, apiKey: String) { self.source = source; self.apiKey = apiKey }

    func redirectedRequest(_ request: URLRequest) -> URLRequest? {
        guard let target = request.url, Self.sameOrigin(source, target),
              target.user == nil, target.password == nil else { return nil }
        var request = request
        request.setValue("Bearer " + apiKey, forHTTPHeaderField: "Authorization")
        return request
    }

    private static func sameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        func port(_ url: URL) -> Int? { url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80) }
        return lhs.scheme?.lowercased() == rhs.scheme?.lowercased()
            && lhs.host?.lowercased() == rhs.host?.lowercased() && port(lhs) == port(rhs)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(redirectedRequest(request))
    }
}
