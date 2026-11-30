import XCTest
@testable import ThoughtStream

private final class FixtureTransport: URLProtocol {
    private static let countLock = NSLock()
    private static var messageCounts: [String: Int] = [:]

    static func messageCount(for key: String) -> Int {
        countLock.lock()
        defer { countLock.unlock() }
        return messageCounts[key, default: 0]
    }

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
        default: status = key?.hasPrefix("Bearer test-openai-") == true ? 200 : 401
        }
        let catalog = url.lastPathComponent == "models"
        if !catalog, let key {
            Self.countLock.lock()
            Self.messageCounts[key, default: 0] += 1
            Self.countLock.unlock()
        }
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
    func testFailedDisconnectPreservesAccountAndKey() throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "library.json")
        let workspace = Workspace(file: file)
        let id = try workspace.connect(name: "Keep account", provider: .openAI, model: "gpt-test", key: "test-openai")
        let account = try XCTUnwrap(workspace.library.accounts.first)
        defer { try? Credentials.remove(account.id) }
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)

        XCTAssertThrowsError(try workspace.disconnect(account))
        XCTAssertEqual(workspace.library.accounts.map(\.id), [account.id])
        XCTAssertEqual(workspace.library.streams.first { $0.id == id }?.accountID, account.id)
        XCTAssertEqual(try Credentials.read(account.id), "test-openai")
    }

    func testCompletedReplyCanBeSavedAfterStorageFailureWithoutAnotherRequest() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "library.json")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FixtureTransport.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let workspace = Workspace(file: file, session: session)
        let key = "test-openai-" + UUID().uuidString
        let id = try workspace.connect(name: "Save retry", provider: .openAI, model: "gpt-test", key: key)
        let account = try XCTUnwrap(workspace.library.accounts.first)
        defer { try? Credentials.remove(account.id) }
        workspace.setDraft("Keep the completed reply", id: id)
        workspace.send(id)
        // The user turn is saved, then storage becomes unavailable before the reply completes.
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        let deadline = Date().addingTimeInterval(8)
        while !workspace.liveText.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(workspace.unsavedReplies[id], "OpenAI reply")
        let unsaved = try XCTUnwrap(workspace.library.streams.first { $0.id == id })
        XCTAssertEqual(unsaved.entries.map(\.text), ["Keep the completed reply"])
        XCTAssertTrue(unsaved.pending)
        XCTAssertTrue(unsaved.error?.contains("Save reply") == true)
        XCTAssertThrowsError(try workspace.reconnect(id, to: account.id))
        workspace.send(id)
        XCTAssertEqual(FixtureTransport.messageCount(for: "Bearer " + key), 1)

        try FileManager.default.removeItem(at: file)
        workspace.saveReply(id)
        workspace.saveReply(id)
        XCTAssertNil(workspace.unsavedReplies[id])
        XCTAssertEqual(FixtureTransport.messageCount(for: "Bearer " + key), 1)
        let restored = Workspace(file: file, session: session)
        let saved = try XCTUnwrap(restored.library.streams.first { $0.id == id })
        XCTAssertEqual(saved.entries.map(\.text), ["Keep the completed reply", "OpenAI reply"])
        XCTAssertFalse(saved.pending)
        XCTAssertNil(saved.error)
    }

    func testDisconnectedChatCanUseNewOrExistingAccountWithoutLosingHistory() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "library.json")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FixtureTransport.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let workspace = Workspace(file: file, session: session)
        defer { for account in workspace.library.accounts { try? Credentials.remove(account.id) } }
        let id = try workspace.connect(name: "Original", provider: .openAI, model: "gpt-test", key: "test-openai")
        workspace.setDraft("Keep the conversation", id: id)
        workspace.send(id)
        let deadline = Date().addingTimeInterval(8)
        while !workspace.liveText.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        workspace.setDraft("Keep this draft too", id: id)
        let original = try XCTUnwrap(workspace.library.streams.first { $0.id == id })
        XCTAssertEqual(original.entries.count, 2)
        try workspace.disconnect(try XCTUnwrap(workspace.library.accounts.first))
        let count = workspace.library.streams.count
        let reconnected = try workspace.connect(name: "New key", provider: .anthropic, model: "claude-test",
                                                key: "test-anthropic", to: id)
        XCTAssertEqual(reconnected, id)
        XCTAssertEqual(workspace.library.streams.count, count)
        XCTAssertEqual(workspace.library.streams.first { $0.id == id }?.entries.map(\.id), original.entries.map(\.id))
        XCTAssertEqual(workspace.library.streams.first { $0.id == id }?.draft, original.draft)

        let other = try workspace.connect(name: "Existing account", provider: .openAI, model: "gpt-test", key: "test-openai")
        let otherAccountID = try XCTUnwrap(workspace.library.streams.first { $0.id == other }?.accountID)
        try workspace.reconnect(id, to: otherAccountID)
        let restored = Workspace(file: file, session: session)
        let chat = try XCTUnwrap(restored.library.streams.first { $0.id == id })
        XCTAssertEqual(chat.accountID, otherAccountID)
        XCTAssertEqual(chat.entries.map(\.id), original.entries.map(\.id))
        XCTAssertEqual(chat.draft, original.draft)
    }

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
