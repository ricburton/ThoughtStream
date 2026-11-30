import XCTest
@testable import ThoughtStream

private final class FixtureTransport: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let openAI = url.host == "api.openai.com"
        let expected = openAI ? "Bearer test-openai" : "test-anthropic"
        let key = request.value(forHTTPHeaderField: openAI ? "Authorization" : "x-api-key")
        let status: Int
        switch key {
        case expected: status = 200
        case "Bearer restricted-key", "restricted-key": status = 403
        default: status = 401
        }
        let catalog = url.lastPathComponent == "models"
        let model = openAI ? "gpt-test" : "claude-test"
        let body: String
        if catalog {
            body = #"{"data":[{"id":"\#(model)"}]}"#
        } else if openAI {
            body = """
            data: {"type":"response.output_text.delta","delta":"OpenAI reply"}

            data: {"type":"response.completed"}

            """
        } else {
            body = """
            data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"Anthropic reply"}}

            data: {"type":"message_stop"}

            """
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": catalog ? "application/json" : "text/event-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor
final class AccountTests: XCTestCase {
    func testConcurrentAccountsRestoreSeparateTranscriptsAndDrafts() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "library.json")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FixtureTransport.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let workspace = Workspace(file: file, session: session)
        defer { for account in workspace.library.accounts { try? Credentials.remove(account.id) } }
        let a = try workspace.connect(name: "Work", provider: .openAI, model: "gpt-test", key: "test-openai")
        let b = try workspace.connect(name: "Studio", provider: .anthropic, model: "claude-test", key: "test-anthropic")
        workspace.setDraft("First question", id: a)
        workspace.setDraft("Second question", id: b)
        workspace.send(a)
        workspace.send(b)
        let deadline = Date().addingTimeInterval(8)
        while !workspace.liveText.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        workspace.setDraft("Next question", id: a)
        let restored = Workspace(file: file, session: session)
        let left = try XCTUnwrap(restored.library.streams.first { $0.id == a })
        let right = try XCTUnwrap(restored.library.streams.first { $0.id == b })
        XCTAssertEqual(left.entries.map(\.text), ["First question", "OpenAI reply"])
        XCTAssertEqual(right.entries.map(\.text), ["Second question", "Anthropic reply"])
        XCTAssertEqual(left.draft, "Next question")
        XCTAssertTrue(right.draft.isEmpty)
        XCTAssertEqual(restored.library.accounts.count, 2)
        let newID = try restored.newStream(for: restored.library.accounts[0])
        XCTAssertNotEqual(newID, a)
        try restored.disconnect(restored.library.accounts[0])
        XCTAssertEqual(restored.library.accounts.count, 1)
        XCTAssertThrowsError(try Credentials.read(try XCTUnwrap(left.accountID)))
        XCTAssertEqual(restored.library.streams.first { $0.id == a }?.entries.count, 2)
    }

    func testSeparateProviderKeysAndStreamFormats() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FixtureTransport.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        for provider in Provider.allCases {
            let id = UUID()
            let key = provider == .openAI ? "test-openai" : "test-anthropic"
            try Credentials.save(key, for: id)
            defer { try? Credentials.remove(id) }
            let stored = try Credentials.read(id)
            XCTAssertEqual(stored, key)
            let models = try await provider.models(key: stored, session: session)
            XCTAssertEqual(models, [provider == .openAI ? "gpt-test" : "claude-test"])
            var reply = ""
            try await provider.stream(key: stored, model: models[0], history: [Entry(role: .user, text: "Hello")], session: session) {
                reply += $0
            }
            XCTAssertEqual(reply, provider.rawValue + " reply")
            do {
                _ = try await provider.models(key: "wrong-key", session: session)
                XCTFail("An invalid key should fail verification")
            } catch let error as Problem {
                XCTAssertTrue(error.localizedDescription.contains("authenticate this request (401)"))
            }
            do {
                _ = try await provider.models(key: "restricted-key", session: session)
                XCTFail("A denied model-list request should fail verification")
            } catch let error as Problem {
                XCTAssertTrue(error.localizedDescription.contains("denied access to list models (403)"))
            }
        }
    }
}
