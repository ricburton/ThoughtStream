import AppKit
import CryptoKit
import Network
import Security

/// OpenRouter's browser authorization returns a user-owned API key using PKCE.
/// Account validation and persistence are the caller's responsibility.
@MainActor
final class OpenRouterOAuth {
    private let configuration: URLSessionConfiguration
    private let timeout: TimeInterval
    private let openBrowser: (URL) -> Bool
    private var signingIn = false

    init(configuration: URLSessionConfiguration = .ephemeral, timeout: TimeInterval = 600,
         openBrowser: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        self.configuration = configuration
        self.timeout = timeout
        self.openBrowser = openBrowser
    }

    func signIn(status: @escaping (String) -> Void) async throws -> String {
        guard !signingIn else { throw Self.error("OpenRouter sign-in is already in progress.") }
        try Task.checkCancellation()
        signingIn = true
        defer { signingIn = false }
        let verifier = try Self.randomToken(bytes: 32)
        let state = try Self.randomToken(bytes: 32)
        let callback = OpenRouterOAuthCallback(state: state, path: "/openrouter/callback/" + (try Self.randomToken(bytes: 16)))
        let requestConfiguration = configuration.copy() as! URLSessionConfiguration
        requestConfiguration.httpCookieStorage = nil
        requestConfiguration.urlCache = nil
        requestConfiguration.timeoutIntervalForRequest = 30
        requestConfiguration.timeoutIntervalForResource = 45
        let session = URLSession(configuration: requestConfiguration, delegate: OpenRouterOAuthRedirectBlocker(), delegateQueue: nil)
        defer { callback.stop(); session.invalidateAndCancel() }

        return try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask { @MainActor in
                try await withTaskCancellationHandler {
                    let callbackURL = try await callback.start()
                    try Task.checkCancellation()
                    let authorizationURL = Self.authorizationURL(callback: callbackURL, verifier: verifier, state: state)
                    status("Continue signing in to OpenRouter in your browser…")
                    guard self.openBrowser(authorizationURL) else {
                        throw Self.error("Could not open your browser for OpenRouter sign-in. Try again.")
                    }
                    let code = try await callback.waitForCode()
                    try Task.checkCancellation()
                    status("Finishing OpenRouter sign-in…")
                    let key = try await Self.exchange(code: code, verifier: verifier, session: session)
                    try Task.checkCancellation()
                    return key
                } onCancel: {
                    session.invalidateAndCancel()
                    Task { @MainActor in callback.stop() }
                }
            }
            group.addTask {
                let seconds = min(600, max(0.01, self.timeout))
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw Self.error("OpenRouter sign-in timed out. Start sign-in again when you're ready.")
            }
            defer { group.cancelAll() }
            guard let key = try await group.next() else { throw CancellationError() }
            return key
        }
    }

    nonisolated static func challenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    nonisolated static func authorizationURL(callback: URL, verifier: String, state: String) -> URL {
        var components = URLComponents(string: "https://openrouter.ai/auth")!
        components.queryItems = [
            URLQueryItem(name: "callback_url", value: callback.absoluteString),
            URLQueryItem(name: "code_challenge", value: challenge(for: verifier)),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "key_label", value: "ThoughtStream")
        ]
        return components.url!
    }

    nonisolated private static func randomToken(bytes: Int) throws -> String {
        var data = Data(count: bytes)
        let result = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, bytes, $0.baseAddress!) }
        guard result == errSecSuccess else { throw error("Could not securely start OpenRouter sign-in. Try again.") }
        return base64URL(data)
    }

    nonisolated private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func exchange(code: String, verifier: String, session: URLSession) async throws -> String {
        var request = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/auth/keys")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "code": code, "code_verifier": verifier, "code_challenge_method": "S256"
        ])
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: request) }
        catch {
            if Task.isCancelled || (error as NSError).code == NSURLErrorCancelled { throw CancellationError() }
            throw Self.error("Could not finish OpenRouter sign-in. Check your connection and try signing in again.")
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            // The server can echo authorization material in an error response.
            // A fixed error keeps codes, verifiers and keys out of the UI/logs.
            throw Self.error("OpenRouter could not complete sign-in. The authorization may have expired; start sign-in again.")
        }
        guard data.count <= 65_536,
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let key = object["key"] as? String, !key.isEmpty,
              key.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else {
            throw Self.error("OpenRouter did not return a usable API key. Start sign-in again.")
        }
        return key
    }

    nonisolated fileprivate static func error(_ message: String) -> NSError {
        NSError(domain: "ThoughtStream.OpenRouterOAuth", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

private final class OpenRouterOAuthRedirectBlocker: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// A short-lived HTTP callback bound only to the IPv4 loopback interface.
/// Invalid paths/states get a fixed error page and leave the valid login alive.
@MainActor
private final class OpenRouterOAuthCallback {
    private let state: String
    private let path: String
    private let queue = DispatchQueue(label: "com.thoughtstream.openrouter-oauth")
    private var listener: NWListener?
    private var callbackURL: URL?
    private var startup: CheckedContinuation<URL, Error>?
    private var codeWaiter: CheckedContinuation<String, Error>?
    private var result: Result<String, Error>?
    private var claimed = false
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var buffers: [ObjectIdentifier: Data] = [:]
    private var idleTasks: [ObjectIdentifier: Task<Void, Never>] = [:]

    init(state: String, path: String) { self.state = state; self.path = path }

    func start() async throws -> URL {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            if let callbackURL { continuation.resume(returning: callbackURL); return }
            if let result {
                switch result {
                case .failure(let error): continuation.resume(throwing: error)
                case .success: continuation.resume(throwing: CancellationError())
                }
                return
            }
            startup = continuation
            do {
                let parameters = NWParameters.tcp
                parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(IPv4Address("127.0.0.1")!), port: .any)
                let listener = try NWListener(using: parameters)
                self.listener = listener
                listener.stateUpdateHandler = { [weak self] value in
                    Task { @MainActor in self?.listenerChanged(value) }
                }
                listener.newConnectionHandler = { [weak self] connection in
                    Task { @MainActor in
                        guard let self else { connection.cancel(); return }
                        self.accept(connection)
                    }
                }
                listener.start(queue: queue)
            } catch {
                finish(.failure(OpenRouterOAuth.error("Could not start the local OpenRouter sign-in callback. Try again.")))
            }
        }
    }

    func waitForCode() async throws -> String {
        try Task.checkCancellation()
        if let result { return try result.get() }
        return try await withCheckedThrowingContinuation { codeWaiter = $0 }
    }

    func stop() { finish(.failure(CancellationError())) }

    private func listenerChanged(_ value: NWListener.State) {
        guard result == nil else { return }
        switch value {
        case .ready:
            guard let port = listener?.port,
                  let url = URL(string: "http://localhost:\(port.rawValue)\(path)") else {
                finish(.failure(OpenRouterOAuth.error("Could not start the local OpenRouter sign-in callback. Try again.")))
                return
            }
            callbackURL = url
            startup?.resume(returning: url); startup = nil
        case .failed:
            finish(.failure(OpenRouterOAuth.error("The local OpenRouter sign-in callback stopped. Start sign-in again.")))
        case .cancelled:
            if !claimed { finish(.failure(CancellationError())) }
        default: break
        }
    }

    private func accept(_ connection: NWConnection) {
        guard result == nil, !claimed, connections.count < 8 else { connection.cancel(); return }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        buffers[id] = Data()
        idleTasks[id] = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 5_000_000_000) }
            catch { return }
            self?.close(id)
        }
        connection.start(queue: queue)
        receive(connection, id: id)
    }

    private func receive(_ connection: NWConnection, id: ObjectIdentifier) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, complete, error in
            Task { @MainActor in
                guard let self, self.connections[id] != nil else { return }
                if let data { self.buffers[id, default: Data()].append(data) }
                let buffer = self.buffers[id] ?? Data()
                if buffer.count > 16_384 {
                    self.respond(connection, id: id, status: 431, message: "This sign-in request could not be accepted.")
                } else if let boundary = buffer.range(of: Data("\r\n\r\n".utf8)) {
                    self.handle(Data(buffer[..<boundary.lowerBound]), connection: connection, id: id)
                } else if complete || error != nil {
                    self.close(id)
                } else {
                    self.receive(connection, id: id)
                }
            }
        }
    }

    private func handle(_ header: Data, connection: NWConnection, id: ObjectIdentifier) {
        guard !claimed, result == nil, let text = String(data: header, encoding: .utf8), let callbackURL else {
            respond(connection, id: id, status: 400, message: "This sign-in request could not be accepted."); return
        }
        let lines = text.components(separatedBy: "\r\n")
        let first = (lines.first ?? "").split(separator: " ", omittingEmptySubsequences: false)
        guard first.count == 3, first[2] == "HTTP/1.1" || first[2] == "HTTP/1.0" else {
            respond(connection, id: id, status: 400, message: "This sign-in request could not be accepted."); return
        }
        guard first[0] == "GET" else {
            respond(connection, id: id, status: 405, message: "This sign-in request could not be accepted."); return
        }
        let hosts = lines.dropFirst().compactMap { line -> String? in
            guard let colon = line.firstIndex(of: ":"), line[..<colon].lowercased() == "host" else { return nil }
            return String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces).lowercased()
        }
        guard hosts == ["localhost:\(callbackURL.port!)"], first[1].hasPrefix("/"),
              let components = URLComponents(string: "http://localhost:\(callbackURL.port!)" + first[1]),
              components.fragment == nil, components.percentEncodedPath == path else {
            respond(connection, id: id, status: 404, message: "This sign-in request could not be accepted."); return
        }
        let query = components.queryItems ?? []
        let states = query.filter { $0.name == "state" }
        let codes = query.filter { $0.name == "code" }
        let errors = query.filter { $0.name == "error" }
        if errors.count == 1, codes.isEmpty, states.isEmpty || (states.count == 1 && matchesState(states[0].value ?? "")) {
            claimed = true; listener?.cancel()
            respond(connection, id: id, status: 200, message: "Sign-in was not completed. Return to ThoughtStream to try again.",
                    outcome: .failure(OpenRouterOAuth.error("OpenRouter sign-in was not completed. Try again when you're ready.")))
            return
        }
        guard states.count == 1, matchesState(states[0].value ?? ""), errors.isEmpty,
              codes.count == 1, let code = codes[0].value, !code.isEmpty, code.count <= 4096,
              code.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else {
            respond(connection, id: id, status: 400, message: "This sign-in request could not be accepted. Return to the OpenRouter sign-in page and try again.")
            return
        }
        claimed = true; listener?.cancel()
        respond(connection, id: id, status: 200, message: "Return to ThoughtStream to finish connecting your OpenRouter account.", outcome: .success(code))
    }

    private func matchesState(_ candidate: String) -> Bool {
        let expected = Array(state.utf8), received = Array(candidate.utf8)
        guard expected.count == received.count else { return false }
        return zip(expected, received).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private func respond(_ connection: NWConnection, id: ObjectIdentifier, status: Int, message: String,
                         outcome: Result<String, Error>? = nil) {
        idleTasks.removeValue(forKey: id)?.cancel()
        let body = """
        <!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>ThoughtStream · OpenRouter</title></head><body><main><h1>ThoughtStream</h1><p>\(message)</p><p>You can close this tab.</p></main></body></html>
        """
        let bytes = Data(body.utf8)
        let reason = status == 200 ? "OK" : status == 404 ? "Not Found" : status == 405 ? "Method Not Allowed" : "Bad Request"
        let headers = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(bytes.count)\r\nCache-Control: no-store\r\nPragma: no-cache\r\nReferrer-Policy: no-referrer\r\nContent-Security-Policy: default-src 'none'; frame-ancestors 'none'\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(headers.utf8) + bytes, completion: .contentProcessed { [weak self] _ in
            Task { @MainActor in
                guard let self else { connection.cancel(); return }
                self.close(id)
                if let outcome { self.finish(outcome) }
            }
        })
    }

    private func close(_ id: ObjectIdentifier) {
        idleTasks.removeValue(forKey: id)?.cancel()
        buffers.removeValue(forKey: id)
        connections.removeValue(forKey: id)?.cancel()
    }

    private func finish(_ outcome: Result<String, Error>) {
        guard result == nil else { return }
        result = outcome
        listener?.cancel(); listener = nil
        for id in Array(connections.keys) { close(id) }
        if let startup {
            self.startup = nil
            switch outcome {
            case .failure(let error): startup.resume(throwing: error)
            case .success: startup.resume(throwing: CancellationError())
            }
        }
        codeWaiter?.resume(with: outcome); codeWaiter = nil
    }
}
