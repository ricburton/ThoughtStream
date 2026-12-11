import XCTest
import os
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
        XCTAssertEqual(workspace.unsavedReplies[id]?.text, "OpenAI reply")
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
                                                key: "test-anthropic", attachTo: id)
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
        let inserted = try workspace.newStream(for: workspace.library.accounts[0], after: a)
        try workspace.setClosed(true, id: b)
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
        XCTAssertEqual(right.isClosed, true)
        XCTAssertTrue(try XCTUnwrap(restored.library.streams.first { $0.id == inserted }).entries.isEmpty)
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

    func testClosedChatsRestoreDraftAndOrderAcrossLaunches() throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "library.json")
        let workspace = Workspace(file: file)
        let first = try XCTUnwrap(workspace.library.streams.first?.id)
        let draft = try workspace.newStream(for: nil, after: first)
        workspace.setDraft("Keep this draft", id: draft)
        try workspace.setClosed(true, id: draft)
        let restored = Workspace(file: file)
        XCTAssertEqual(restored.library.streams[1].id, draft)
        XCTAssertEqual(restored.library.streams[1].isClosed, true)
        try restored.setClosed(false, id: draft)
        let bound = try restored.connect(name: "Studio", provider: .anthropic, model: "fixture", key: "fixture", attachTo: draft)
        defer { for account in restored.library.accounts { try? Credentials.remove(account.id) } }
        XCTAssertEqual(bound, draft)
        let reopened = Workspace(file: file).library.streams[1]
        XCTAssertEqual(reopened.draft, "Keep this draft")
        XCTAssertNotNil(reopened.accountID)
        XCTAssertEqual(reopened.isClosed, false)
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

private final class ResearchTransport: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        do {
            var data = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 1024)
                while true {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count < 0 { throw Problem("Could not read fixture request") }
                    if count == 0 { break }
                    data.append(contentsOf: buffer.prefix(count))
                }
            }
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let tools = try XCTUnwrap(body["tools"] as? [[String: Any]])
            let events: [String]
            if request.url?.host == "api.openai.com" {
                XCTAssertEqual(tools.first?["type"] as? String, "web_search")
                XCTAssertEqual(tools.first?["external_web_access"] as? Bool, true)
                XCTAssertNotNil(body["instructions"])
                events = [
                    #"{"type":"response.web_search_call.searching"}"#,
                    #"{"type":"response.output_text.delta","delta":"🌍 Source"}"#,
                    #"{"type":"response.completed","response":{"output":[{"type":"message","content":[{"type":"output_text","text":"🌍 Source","annotations":[{"type":"url_citation","start_index":2,"end_index":8,"url":"https://example.org/page","title":"Source"}]}]}]}}"#
                ]
            } else {
                XCTAssertEqual(tools.compactMap { $0["name"] as? String }, ["web_search", "web_fetch"])
                XCTAssertEqual((tools.last?["citations"] as? [String: Bool])?["enabled"], true)
                let turns = try XCTUnwrap(body["messages"] as? [[String: Any]])
                if turns.last?["role"] as? String == "user" {
                    events = [
                        #"{"type":"content_block_start","index":0,"content_block":{"type":"server_tool_use","id":"tool","name":"web_fetch","input":{}}}"#,
                        #"{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"url\":\"https://example.org/page\"}"}}"#,
                        #"{"type":"content_block_stop","index":0}"#,
                        #"{"type":"message_delta","delta":{"stop_reason":"pause_turn"}}"#,
                        #"{"type":"message_stop"}"#
                    ]
                } else {
                    let replay = try XCTUnwrap(turns.last?["content"] as? [[String: Any]])
                    XCTAssertEqual((replay.first?["input"] as? [String: String])?["url"], "https://example.org/page")
                    events = [
                        #"{"type":"content_block_start","index":0,"content_block":{"type":"web_fetch_tool_result","tool_use_id":"tool","content":{"type":"web_fetch_result","url":"https://example.org/page","content":{"type":"document","title":"Source"}}}}"#,
                        #"{"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}"#,
                        #"{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"A fact."}}"#,
                        #"{"type":"content_block_delta","index":1,"delta":{"type":"citations_delta","citation":{"type":"char_location","document_index":0}}}"#,
                        #"{"type":"content_block_delta","index":1,"delta":{"type":"citations_delta","citation":{"type":"web_search_result_location","url":"https://example.net/other","encrypted_index":"opaque","title":"Other"}}}"#,
                        #"{"type":"message_delta","delta":{"stop_reason":"end_turn"}}"#,
                        #"{"type":"message_stop"}"#
                    ]
                }
            }
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "text/event-stream"])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(events.map { "data: " + $0 + "\n\n" }.joined().utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
}

extension AccountTests {
    func testWebResearchThroughChatPersistsCitationsAndFollowUpContext() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "library.json")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ResearchTransport.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let workspace = Workspace(file: file, session: session)
        defer { for account in workspace.library.accounts { try? Credentials.remove(account.id) } }
        for provider in Provider.allCases {
            let id = try workspace.connect(name: provider.rawValue, provider: provider, model: "fixture", key: "fixture")
            workspace.setDraft("Read https://example.org/page", id: id)
            workspace.send(id)
            try FileManager.default.removeItem(at: file)
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
            let deadline = Date().addingTimeInterval(8)
            while workspace.liveText[id] != nil && Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
            let completed = try XCTUnwrap(workspace.unsavedReplies[id])
            try FileManager.default.removeItem(at: file)
            workspace.saveReply(id)
            let chat = try XCTUnwrap(Workspace(file: file).library.streams.first { $0.id == id })
            XCTAssertEqual(chat.entries.last?.id, completed.id)
            XCTAssertNil(chat.error)
            XCTAssertFalse(chat.pending)
            let answer = try XCTUnwrap(chat.entries.last)
            let messages = try XCTUnwrap(chat.entries.first?.modelLog).map(\.message)
            XCTAssertTrue(messages.contains("Request to " + provider.rawValue + " · fixture"))
            XCTAssertTrue(messages.contains("Reply started"))
            XCTAssertEqual(messages.last, "Reply completed")
            XCTAssertTrue(messages.contains(provider == .openAI ? "Searching the web…" : "Fetch · https://example.org/page"))
            if provider == .anthropic { XCTAssertTrue(messages.contains("Resuming paused research")) }
            let cites = try XCTUnwrap(answer.citations)
            let linked = try XCTUnwrap(MarkdownReply(answer.text, citations: cites).blocks.first?.cells.first)
            XCTAssertEqual(linked.runs.compactMap { $0.link?.absoluteString }.first, "https://example.org/page")
            if provider == .openAI {
                XCTAssertEqual(String(linked.characters), "🌍 Source")
                let run = try XCTUnwrap(linked.runs.first { $0.link != nil })
                XCTAssertEqual(String(linked[run.range].characters), "Source")
            } else {
                XCTAssertEqual(String(linked.characters), "A fact. [Source] [Other]")
                let followUp = try provider.chatBody(model: "fixture", history: chat.entries, browsing: true)
                let messages = try XCTUnwrap(followUp["messages"] as? [[String: Any]])
                let content = try XCTUnwrap(messages.last?["content"] as? [[String: Any]])
                XCTAssertEqual(content.count, 3)
                XCTAssertEqual((content.last?["citations"] as? [[String: Any]])?.last?["encrypted_index"] as? String, "opaque")
            }
            workspace.setWebResearch(false, id: id)
            let saved = try XCTUnwrap(Workspace(file: file).library.streams.first { $0.id == id })
            XCTAssertFalse(saved.usesWebResearch)
            let off = try provider.chatBody(model: "fixture", history: chat.entries, browsing: saved.usesWebResearch)
            XCTAssertNil(off["tools"])
            XCTAssertNil(off["system"])
            XCTAssertNil(off["instructions"])
        }
        XCTAssertTrue(try XCTUnwrap(workspace.library.streams.first).usesWebResearch)
    }
}


@MainActor
private final class TestReplyExecution: ReplyBackgroundExecution {
    let expire: @MainActor () -> Void
    var stages: [ReplyStage] = []
    var completions: [Bool] = []

    init(expire: @escaping @MainActor () -> Void) { self.expire = expire }
    func update(stage: ReplyStage) { stages.append(stage) }
    func finish(success: Bool) { completions.append(success) }
}

private final class InterruptedReplyTransport: URLProtocol {
    static let finishReply = OSAllocatedUnfairLock(initialState: false)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let finish = Self.finishReply.withLock { $0 }
        let answer = finish ? "Complete reply" : "First words"
        let events = [
            #"{"type":"response.web_search_call.searching"}"#,
            #"{"type":"response.output_text.delta","delta":"\#(answer)"}"#
        ]
        let body = events.map { "data: " + $0 + "\n\n" }.joined()
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": "text/event-stream"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        if finish {
            client?.urlProtocol(self, didLoad: Data("data: {\"type\":\"response.completed\"}\n\n".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}

extension AccountTests {
    func testBackgroundExpirationPreservesPartialReplyAndRetryReplacesIt() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "library.json")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [InterruptedReplyTransport.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        InterruptedReplyTransport.finishReply.withLock { $0 = false }
        var executions: [TestReplyExecution] = []
        let workspace = Workspace(file: file, session: session) { expire in
            let execution = TestReplyExecution(expire: expire)
            executions.append(execution)
            return execution
        }
        let id = try workspace.connect(name: "Work", provider: .openAI, model: "fixture", key: "fixture")
        defer { for account in workspace.library.accounts { try? Credentials.remove(account.id) } }
        workspace.setDraft("One question", id: id)
        workspace.send(id)
        workspace.send(id)
        let deadline = Date().addingTimeInterval(8)
        while workspace.liveText[id] != "First words" && Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(workspace.liveText[id], "First words")
        XCTAssertEqual(executions.count, 1)
        let first = try XCTUnwrap(executions.first)
        XCTAssertEqual(first.stages, [.connected, .researching, .writing])
        first.expire()
        XCTAssertNil(workspace.liveText[id])
        let interrupted = try XCTUnwrap(Workspace(file: file).library.streams.first { $0.id == id })
        XCTAssertTrue(interrupted.pending)
        XCTAssertTrue(interrupted.error?.contains("Background work ended") == true)
        XCTAssertEqual(interrupted.interruptedReply, "First words")
        XCTAssertEqual(interrupted.entries.map(\.text), ["One question"])

        InterruptedReplyTransport.finishReply.withLock { $0 = true }
        workspace.send(id)
        first.expire()  // A late callback for the expired attempt must leave its retry alone.
        let retryDeadline = Date().addingTimeInterval(8)
        while (workspace.liveText[id] != nil || first.completions.isEmpty) && Date() < retryDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(executions.count, 2)
        XCTAssertEqual(first.completions, [false])
        XCTAssertEqual(executions.last?.completions, [true])
        let finished = try XCTUnwrap(Workspace(file: file).library.streams.first { $0.id == id })
        XCTAssertEqual(finished.entries.map(\.text), ["One question", "Complete reply"])
        XCTAssertNil(finished.error)
        XCTAssertNil(finished.interruptedReply)
        XCTAssertFalse(finished.pending)
    }
}

private final class PagedModelTransport: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let cursor = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "after_id" }?.value
        let body: String
        if cursor == "claude-opus-5-5", request.value(forHTTPHeaderField: "x-api-key") == "working-pages" {
            body = #"{"data":[{"id":"claude-fable-5-2"},{"id":"claude-opus-5-5"}],"has_more":false}"#
        } else {
            body = #"{"data":[{"id":"claude-opus-5-5"}],"has_more":true,"last_id":"claude-opus-5-5"}"#
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

extension AccountTests {
    func testVerifiedKeysPreferAvailableFlagshipsAndPreserveFallbacks() async throws {
        let provider = Provider.openAI
        XCTAssertEqual(provider.rankedChatModels(["gpt-6.2-sol", "gpt-6.3-astra", "gpt-6.2-astra", "gpt-image-1"]),
                       ["gpt-6.3-astra", "gpt-6.2-astra", "gpt-6.2-sol"])
        XCTAssertEqual(provider.rankedChatModels(["gpt-6.2-astra", "gpt-test"]), ["gpt-6.2-astra", "gpt-test"])
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PagedModelTransport.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let models = try await Provider.anthropic.models(key: "working-pages", session: session)
        XCTAssertEqual(models, ["claude-fable-5-2", "claude-opus-5-5"])
        do {
            _ = try await Provider.anthropic.models(key: "repeated-page", session: session)
            XCTFail("A repeated cursor should fail verification")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("invalid model list"))
        }
    }
}
