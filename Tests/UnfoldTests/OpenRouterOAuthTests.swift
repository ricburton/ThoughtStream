import XCTest
@testable import ThoughtStream

@MainActor
final class OpenRouterOAuthTests: XCTestCase {
    private var exchangeConfiguration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OpenRouterOAuthFixture.self]
        return configuration
    }

    private func callbackSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = 2
        configuration.timeoutIntervalForResource = 3
        return URLSession(configuration: configuration)
    }

    func testPKCEUsesRFC7636S256AndDoesNotPutVerifierInAuthorizationURL() {
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        XCTAssertEqual(OpenRouterOAuth.challenge(for: verifier), "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        let url = OpenRouterOAuth.authorizationURL(callback: URL(string: "http://localhost:12345/callback")!, verifier: verifier, state: "fixture-state")
        XCTAssertEqual(url.host, "openrouter.ai")
        XCTAssertEqual(url.scheme, "https")
        XCTAssertEqual(url.path, "/auth")
        let query = oauthQuery(url)
        XCTAssertEqual(query["callback_url"], "http://localhost:12345/callback")
        XCTAssertEqual(query["code_challenge_method"], "S256")
        XCTAssertEqual(query["state"], "fixture-state")
        XCTAssertEqual(query["key_label"], "ThoughtStream")
        XCTAssertNil(query["code_verifier"])
        XCTAssertFalse(url.absoluteString.contains(verifier))
    }

    func testLoopbackLoginExchangesCodeAndReturnsKeyWithoutMutatingAccount() async throws {
        defer { OpenRouterOAuthFixture.reset() }
        let browser = callbackSession()
        defer { browser.invalidateAndCancel() }
        var authorizationURL: URL?
        var callback: Task<(Data, URLResponse), Error>?
        var statuses: [String] = []
        let originalKey = OpenRouterConnection.sessionAPIKey
        OpenRouterOAuthFixture.respond = { request, body in
            XCTAssertEqual(request.url?.absoluteString, "https://openrouter.ai/api/v1/auth/keys")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertEqual(body["code"] as? String, "code-fixture")
            XCTAssertEqual(body["code_challenge_method"] as? String, "S256")
            let verifier = body["code_verifier"] as? String ?? ""
            XCTAssertEqual(verifier.count, 43)
            XCTAssertEqual(OpenRouterOAuth.challenge(for: verifier), oauthQuery(authorizationURL!)["code_challenge"])
            return .init(status: 200, body: #"{"key":"returned-key-fixture"}"#)
        }
        let oauth = OpenRouterOAuth(configuration: exchangeConfiguration, openBrowser: { url in
            authorizationURL = url
            let target = oauthCallback(url, code: "code-fixture")
            XCTAssertEqual(target.host, "localhost")
            XCTAssertNotNil(target.port)
            XCTAssertTrue(target.path.hasPrefix("/openrouter/callback/"))
            callback = Task { try await browser.data(from: target) }
            return true
        })
        let key = try await oauth.signIn { statuses.append($0) }
        XCTAssertEqual(key, "returned-key-fixture")
        XCTAssertEqual(OpenRouterConnection.sessionAPIKey, originalKey)
        let (data, response) = try await XCTUnwrap(callback).value
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Cache-Control"), "no-store")
        XCTAssertEqual((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Referrer-Policy"), "no-referrer")
        let html = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(html.contains("Return to ThoughtStream"))
        XCTAssertFalse(html.contains("code-fixture"))
        XCTAssertFalse(html.contains("returned-key-fixture"))
        XCTAssertFalse(html.contains("You are connected"))
        XCTAssertFalse(statuses.joined().contains("code-fixture"))
        XCTAssertFalse(statuses.joined().contains("returned-key-fixture"))
        XCTAssertEqual(OpenRouterOAuthFixture.requests.count, 1)
    }

    func testInvalidStatePathHostMethodAndDuplicateParametersDoNotConsumeLogin() async throws {
        defer { OpenRouterOAuthFixture.reset() }
        OpenRouterOAuthFixture.respond = { _, _ in .init(status: 200, body: #"{"key":"fixture"}"#) }
        let browser = callbackSession()
        defer { browser.invalidateAndCancel() }
        var callback: Task<Void, Error>?
        let oauth = OpenRouterOAuth(configuration: exchangeConfiguration, openBrowser: { url in
            callback = Task { @MainActor in
                var badState = URLComponents(url: oauthCallback(url, code: "wrong-state-code"), resolvingAgainstBaseURL: false)!
                badState.queryItems = [URLQueryItem(name: "code", value: "wrong-state-code"), URLQueryItem(name: "state", value: "wrong-state")]
                let (badData, badResponse) = try await browser.data(from: badState.url!)
                XCTAssertEqual((badResponse as? HTTPURLResponse)?.statusCode, 400)
                XCTAssertFalse(String(decoding: badData, as: UTF8.self).contains("wrong-state-code"))

                var wrongPath = URLComponents(url: oauthCallback(url, code: "fixture-code"), resolvingAgainstBaseURL: false)!
                wrongPath.path += "/extra"
                let (_, pathResponse) = try await browser.data(from: wrongPath.url!)
                XCTAssertEqual((pathResponse as? HTTPURLResponse)?.statusCode, 404)

                for duplicate in ["state", "code"] {
                    var target = URLComponents(url: oauthCallback(url, code: "fixture-code"), resolvingAgainstBaseURL: false)!
                    target.queryItems!.append(URLQueryItem(name: duplicate, value: duplicate == "state" ? oauthQuery(url)["state"] : "fixture-code"))
                    let (_, response) = try await browser.data(from: target.url!)
                    XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 400)
                }

                var wrongHost = URLRequest(url: badState.url!)
                wrongHost.setValue("attacker.invalid", forHTTPHeaderField: "Host")
                let (_, hostResponse) = try await browser.data(for: wrongHost)
                XCTAssertEqual((hostResponse as? HTTPURLResponse)?.statusCode, 404)

                var wrongMethod = URLRequest(url: oauthCallback(url, code: "fixture-code"))
                wrongMethod.httpMethod = "POST"
                let (_, methodResponse) = try await browser.data(for: wrongMethod)
                XCTAssertEqual((methodResponse as? HTTPURLResponse)?.statusCode, 405)
                XCTAssertTrue(OpenRouterOAuthFixture.requests.isEmpty)

                let (_, accepted) = try await browser.data(from: oauthCallback(url, code: "fixture-code"))
                XCTAssertEqual((accepted as? HTTPURLResponse)?.statusCode, 200)
            }
            return true
        })
        let key = try await oauth.signIn { _ in }
        XCTAssertEqual(key, "fixture")
        try await XCTUnwrap(callback).value
        XCTAssertEqual(OpenRouterOAuthFixture.requests.count, 1)
    }

    func testDenialWithoutStateEndsOnlyTheMatchingRandomCallback() async throws {
        defer { OpenRouterOAuthFixture.reset() }
        let browser = callbackSession()
        defer { browser.invalidateAndCancel() }
        var callback: Task<(Data, URLResponse), Error>?
        let oauth = OpenRouterOAuth(configuration: exchangeConfiguration, openBrowser: { url in
            var target = URLComponents(string: oauthQuery(url)["callback_url"]!)!
            target.queryItems = [URLQueryItem(name: "error", value: "access_denied"),
                                 URLQueryItem(name: "error_description", value: "provider-secret")]
            callback = Task { try await browser.data(from: target.url!) }
            return true
        })
        do {
            _ = try await oauth.signIn { _ in }
            XCTFail("A denied authorization must not return a key")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("not completed"))
            XCTAssertFalse(error.localizedDescription.contains("provider-secret"))
        }
        let (data, response) = try await XCTUnwrap(callback).value
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("provider-secret"))
        XCTAssertTrue(OpenRouterOAuthFixture.requests.isEmpty)
    }

    func testCancellationWhileWaitingClosesLoopbackListener() async throws {
        defer { OpenRouterOAuthFixture.reset() }
        let opened = expectation(description: "Browser opened after loopback listener is ready")
        var callbackURL: URL?
        let oauth = OpenRouterOAuth(configuration: exchangeConfiguration, openBrowser: { url in
            callbackURL = URL(string: oauthQuery(url)["callback_url"]!)!
            opened.fulfill()
            return true
        })
        let attempt = Task { try await oauth.signIn { _ in } }
        await fulfillment(of: [opened], timeout: 3)
        attempt.cancel()
        do {
            _ = try await attempt.value
            XCTFail("Cancelled sign-in must not return a key")
        } catch { XCTAssertTrue(error is CancellationError) }
        try await assertListenerClosed(try XCTUnwrap(callbackURL))
        XCTAssertTrue(OpenRouterOAuthFixture.requests.isEmpty)
    }

    func testTimeoutClosesListenerWithoutExchangingCode() async throws {
        defer { OpenRouterOAuthFixture.reset() }
        var callbackURL: URL?
        let oauth = OpenRouterOAuth(configuration: exchangeConfiguration, timeout: 0.2, openBrowser: { url in
            callbackURL = URL(string: oauthQuery(url)["callback_url"]!)!
            return true
        })
        do {
            _ = try await oauth.signIn { _ in }
            XCTFail("A timed out login must not return a key")
        } catch { XCTAssertTrue(error.localizedDescription.contains("timed out")) }
        try await assertListenerClosed(try XCTUnwrap(callbackURL))
        XCTAssertTrue(OpenRouterOAuthFixture.requests.isEmpty)
    }

    func testCancellationDuringExchangeDoesNotReturnLateKey() async throws {
        defer { OpenRouterOAuthFixture.reset() }
        let exchanging = expectation(description: "Authorization code exchange started")
        OpenRouterOAuthFixture.respond = { _, _ in exchanging.fulfill(); return nil }
        let browser = callbackSession()
        defer { browser.invalidateAndCancel() }
        var callback: Task<(Data, URLResponse), Error>?
        let oauth = OpenRouterOAuth(configuration: exchangeConfiguration, openBrowser: { url in
            callback = Task { try await browser.data(from: oauthCallback(url, code: "fixture-code")) }
            return true
        })
        let attempt = Task { try await oauth.signIn { _ in } }
        await fulfillment(of: [exchanging], timeout: 3)
        attempt.cancel()
        do {
            _ = try await attempt.value
            XCTFail("Cancellation during exchange must not return an account credential")
        } catch { XCTAssertTrue(error is CancellationError) }
        _ = try await XCTUnwrap(callback).value
        XCTAssertEqual(OpenRouterOAuthFixture.requests.count, 1)
    }

    func testFailedExchangesAndRedirectResponsesNeverExposeSecretsOrFollowLocation() async throws {
        let browser = callbackSession()
        defer { browser.invalidateAndCancel(); OpenRouterOAuthFixture.reset() }
        for status in [403, 302, 200] {
            OpenRouterOAuthFixture.reset()
            OpenRouterOAuthFixture.respond = { _, _ in
                .init(status: status, body: #"{"error":"secret-exchange-code secret-verifier secret-key","key":"invalid key"}"#,
                      headers: ["Location": "https://attacker.invalid/secret-exchange-code"])
            }
            var callback: Task<(Data, URLResponse), Error>?
            let oauth = OpenRouterOAuth(configuration: exchangeConfiguration, openBrowser: { url in
                callback = Task { try await browser.data(from: oauthCallback(url, code: "secret-exchange-code")) }
                return true
            })
            do {
                _ = try await oauth.signIn { _ in }
                XCTFail("The exchange must fail")
            } catch {
                XCTAssertFalse(error.localizedDescription.contains("secret-exchange-code"))
                XCTAssertFalse(error.localizedDescription.contains("secret-verifier"))
                XCTAssertFalse(error.localizedDescription.contains("secret-key"))
                XCTAssertFalse(error.localizedDescription.contains("invalid key"))
            }
            _ = try await XCTUnwrap(callback).value
            XCTAssertEqual(OpenRouterOAuthFixture.requests.count, 1)
            XCTAssertEqual(OpenRouterOAuthFixture.requests.first?.url?.host, "openrouter.ai")
        }
    }

    func testEachAttemptGetsFreshStateChallengeAndCallbackPath() async throws {
        var urls: [URL] = []
        let oauth = OpenRouterOAuth(configuration: exchangeConfiguration, openBrowser: { urls.append($0); return false })
        for _ in 0..<2 {
            do {
                _ = try await oauth.signIn { _ in }
                XCTFail("A failed browser open must end the login")
            } catch { XCTAssertTrue(error.localizedDescription.contains("Could not open your browser")) }
        }
        XCTAssertEqual(urls.count, 2)
        XCTAssertNotEqual(oauthQuery(urls[0])["state"], oauthQuery(urls[1])["state"])
        XCTAssertNotEqual(oauthQuery(urls[0])["code_challenge"], oauthQuery(urls[1])["code_challenge"])
        let first = URL(string: oauthQuery(urls[0])["callback_url"]!)!, second = URL(string: oauthQuery(urls[1])["callback_url"]!)!
        XCTAssertNotEqual(first.path, second.path)
        try await assertListenerClosed(first)
        try await assertListenerClosed(second)
    }

    private func assertListenerClosed(_ url: URL, file: StaticString = #filePath, line: UInt = #line) async throws {
        let browser = callbackSession()
        defer { browser.invalidateAndCancel() }
        do {
            _ = try await browser.data(from: url)
            XCTFail("The OAuth callback listener must close with the attempt", file: file, line: line)
        } catch {
            XCTAssertEqual((error as NSError).domain, NSURLErrorDomain, file: file, line: line)
        }
    }
}

private func oauthQuery(_ url: URL) -> [String: String] {
    Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).compactMap {
        guard let value = $0.value else { return nil }
        return ($0.name, value)
    })
}

private func oauthCallback(_ authorizationURL: URL, code: String) -> URL {
    let query = oauthQuery(authorizationURL)
    var callback = URLComponents(string: query["callback_url"]!)!
    callback.queryItems = [URLQueryItem(name: "code", value: code), URLQueryItem(name: "state", value: query["state"])]
    return callback.url!
}

private final class OpenRouterOAuthFixture: URLProtocol {
    struct Response {
        var status: Int
        var body: String
        var headers: [String: String] = [:]
    }
    nonisolated(unsafe) static var respond: ((URLRequest, [String: Any]) -> Response?)?
    private static let lock = NSLock()
    nonisolated(unsafe) private static var recorded: [URLRequest] = []
    static var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return recorded }
    static func reset() { lock.lock(); recorded = []; lock.unlock(); respond = nil }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                data.append(buffer, count: count)
            }
            stream.close()
        }
        Self.lock.lock(); Self.recorded.append(request); Self.lock.unlock()
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard let response = Self.respond?(request, body) else { return }
        let http = HTTPURLResponse(url: request.url!, statusCode: response.status, httpVersion: "HTTP/1.1", headerFields: response.headers)!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(response.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
