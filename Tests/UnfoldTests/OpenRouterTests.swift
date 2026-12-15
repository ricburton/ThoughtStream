import XCTest
@testable import ThoughtStream

@MainActor
final class OpenRouterTests: XCTestCase {
    private var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OpenRouterFixture.self]
        return configuration
    }

    func testKeyValidationIsMetadataOnlyAndErrorsDoNotEchoCredentials() async throws {
        defer { OpenRouterFixture.reset() }
        OpenRouterFixture.respond = { request, _ in
            XCTAssertEqual(request.url?.absoluteString, "https://openrouter.ai/api/v1/key")
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer accepted-fixture")
            return (200, "{\"data\":{\"label\":\"Fixture\"}}")
        }
        try await OpenRouterConnection.checkAPIKey("accepted-fixture", configuration: configuration)
        OpenRouterFixture.respond = { _, _ in (401, "{\"error\":{\"message\":\"secret-fixture\"}}") }
        do {
            try await OpenRouterConnection.checkAPIKey("secret-fixture", configuration: configuration)
            XCTFail("A rejected key cannot connect")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("rejected"))
            XCTAssertFalse(error.localizedDescription.contains("secret-fixture"))
        }
        XCTAssertThrowsError(try OpenRouterClient.validateKey("two keys"))
        XCTAssertThrowsError(try OpenRouterClient.validateKey("key\nheader"))
    }

    func testDiscoveryUsesFullLiveCatalogAndKeepsCapabilityMetadata() async throws {
        defer { OpenRouterFixture.reset() }
        OpenRouterFixture.respond = { request, _ in
            XCTAssertEqual(request.url?.path, "/api/v1/models")
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertEqual(query.first { $0.name == "output_modalities" }?.value, "text")
            XCTAssertEqual(query.first { $0.name == "endpoints" }?.value, "/api/v1/chat/completions")
            XCTAssertFalse(query.contains { $0.name == "limit" })
            return (200, #"{"data":[{"id":"vendor/new-release:free","name":"New Release","architecture":{"input_modalities":["text","image"],"output_modalities":["text"]},"supported_parameters":["tools","reasoning"],"context_length":200000},{"id":"vendor/chat","name":"Chat","supported_parameters":[]},{"id":"vendor/chat"},{"id":"vendor/embed","architecture":{"output_modalities":["embeddings"]}},{"id":"vendor/extract","endpoints":["/api/alpha/extractions"]},{"id":""}]}"#)
        }
        let models = try await OpenRouterConnection.models(apiKey: "fixture", configuration: configuration)
        XCTAssertEqual(models.compactMap { $0["model"] as? String }, ["vendor/chat", "vendor/new-release:free"])
        XCTAssertEqual(models[0]["supportsTools"] as? Bool, false)
        XCTAssertEqual(models[1]["supportsTools"] as? Bool, true)
        XCTAssertEqual(models[1]["supportsImages"] as? Bool, true)
        XCTAssertEqual(models[1]["contextWindow"] as? Int, 200_000)
    }

    func testRequestsUseSelectedModelAndOnlyOfferSupportedTools() throws {
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = OpenRouterClient(apiKey: "fixture", session: session)
        let request = try client.chatRequest(model: "vendor/brand-new:extended", messages: [["role": "user", "content": "Hello"]], tools: [])
        XCTAssertEqual(request.url?.absoluteString, "https://openrouter.ai/api/v1/chat/completions")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-OpenRouter-Title"), "ThoughtStream")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "vendor/brand-new:extended")
        XCTAssertEqual(body["stream"] as? Bool, true)
        XCTAssertNil(body["tools"])
        XCTAssertNil(body["reasoning"], "Do not force unsupported provider parameters")
        XCTAssertNil(body["max_tokens"], "Do not impose a small response cap")
    }

    func testParserPreservesReasoningBlocksAndFragmentedToolCalls() throws {
        var parser = OpenRouterStreamParser()
        for line in [
            ": OPENROUTER PROCESSING",
            #"data: {"choices":[{"delta":{"reasoning_details":[{"type":"reasoning.text","text":"Inspect.","index":0}]}}]}"#,
            #"data: {"choices":[{"delta":{"reasoning_details":[{"type":"reasoning.encrypted","data":"opaque","index":1}],"tool_calls":[{"index":0,"id":"call-one","function":{"name":"list_directory","arguments":"{"}}]}}]}"#,
            #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"}"}}]},"finish_reason":"tool_calls"}]}"#
        ] { _ = try parser.consume(line) }
        _ = try parser.finish()
        XCTAssertEqual(parser.reply.content.toolCalls.first?.name, "list_directory")
        XCTAssertEqual(parser.reply.content.reasoning, "Inspect.")
        let replay = try XCTUnwrap(parser.reply.message["reasoning_details"] as? [[String: Any]])
        XCTAssertEqual(replay.count, 2)
        XCTAssertEqual(replay[1]["data"] as? String, "opaque")
        var errorParser = OpenRouterStreamParser()
        XCTAssertThrowsError(try errorParser.consume(#"data: {"error":{"code":402,"message":"secret-key"}}"#)) {
            XCTAssertTrue($0.localizedDescription.contains("credits"))
            XCTAssertFalse($0.localizedDescription.contains("secret-key"))
        }
    }

    func testStreamingRedactionHandlesSecretsSplitAcrossDeltas() {
        var redactor = OpenRouterStreamRedactor(secret: "key-fixture")
        let result = ["Echo: ke", "y-f", "ixture", ". End."].map { redactor.feed($0) }.joined() + redactor.finish()
        XCTAssertEqual(result, "Echo: [redacted]. End.")
        var prefix = OpenRouterStreamRedactor(secret: "abcdef")
        XCTAssertEqual(prefix.feed("abacus") + prefix.finish(), "abacus")
    }

    func testReasoningFragmentsMergeUntilSignatureAndKeepEmptyArrays() throws {
        var parser = OpenRouterStreamParser()
        for line in [
            #"data: {"choices":[{"delta":{"reasoning_details":[{"type":"reasoning.text","text":"First ","index":0}]}}]}"#,
            #"data: {"choices":[{"delta":{"reasoning_details":[{"type":"reasoning.text","text":"block.","index":0}]}}]}"#,
            #"data: {"choices":[{"delta":{"reasoning_details":[{"type":"reasoning.text","signature":"signed","index":0}]}}]}"#,
            #"data: {"choices":[{"delta":{"reasoning_details":[{"type":"reasoning.text","text":"Second block.","index":0}]}}]}"#,
            #"data: {"choices":[{"delta":{"reasoning_details":[{"type":"reasoning.summary","summary":"Summary ","index":0}]}}]}"#,
            #"data: {"choices":[{"delta":{"reasoning_details":[{"type":"reasoning.summary","summary":"continues.","index":0}],"content":"Done"},"finish_reason":"stop"}]}"#
        ] { _ = try parser.consume(line) }
        _ = try parser.finish()
        let details = try XCTUnwrap(parser.reply.reasoningDetails)
        XCTAssertEqual(details.count, 3)
        XCTAssertEqual(details[0]["text"] as? String, "First block.")
        XCTAssertEqual(details[0]["signature"] as? String, "signed")
        XCTAssertEqual(details[1]["text"] as? String, "Second block.")
        XCTAssertEqual(details[2]["summary"] as? String, "Summary continues.")
        var empty = OpenRouterStreamParser()
        _ = try empty.consume(#"data: {"choices":[{"delta":{"reasoning_details":[],"content":"Done"},"finish_reason":"stop"}]}"#)
        _ = try empty.finish()
        XCTAssertEqual((empty.reply.message["reasoning_details"] as? [[String: Any]])?.count, 0)
    }

    func testConversationStreamsCapturesKeyAndRetainsSeededHistory() async throws {
        let oldKey = OpenRouterConnection.sessionAPIKey
        defer { OpenRouterConnection.sessionAPIKey = oldKey; OpenRouterFixture.reset() }
        OpenRouterConnection.sessionAPIKey = "active-fixture"
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let connection = OpenRouterConnection(session: session)
        defer { connection.stop() }
        connection.seed(from: [StreamRecord(kind: StreamKind.user.rawValue, text: "Earlier question"),
                               StreamRecord(kind: StreamKind.prose.rawValue, text: "Earlier answer"),
                               StreamRecord(kind: StreamKind.user.rawValue, text: "Still queued", queuedMessageID: "queued")])
        OpenRouterFixture.respond = { request, body in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer active-fixture")
            XCTAssertEqual(body["model"] as? String, "vendor/fixture")
            XCTAssertNil(body["tools"])
            let messages = body["messages"] as? [[String: Any]] ?? []
            XCTAssertEqual(messages.compactMap { $0["content"] as? String }.suffix(3), ["Earlier question", "Earlier answer", "Now"])
            return (200, [#"data: {"choices":[{"delta":{"content":"Echo active-"}}]}"#,
                          #"data: {"choices":[{"delta":{"content":"fixture"},"finish_reason":"stop"}]}"#].joined(separator: "\n") + "\n")
        }
        let done = expectation(description: "OpenRouter reply")
        var events: [[String: Any]] = []
        connection.onEvent = { event in
            events.append(event)
            if event["method"] as? String == "turn/completed" { done.fulfill() }
        }
        try connection.send(text: "Now", images: [], model: "vendor/fixture", project: FileManager.default.temporaryDirectory,
                            modelRecord: ["supportsTools": false])
        OpenRouterConnection.sessionAPIKey = "replacement-fixture"
        await fulfillment(of: [done], timeout: 3)
        let serialized = String(decoding: try JSONSerialization.data(withJSONObject: events), as: UTF8.self)
        XCTAssertFalse(serialized.contains("active-fixture"))
        XCTAssertTrue(serialized.contains("[redacted]"))
        XCTAssertEqual(completion(events)?["status"] as? String, "completed")
        XCTAssertFalse(connection.isBusy)
    }

    func testToolRoundTripPreservesReasoningAndRunsToolsInProject() async throws {
        let oldKey = OpenRouterConnection.sessionAPIKey
        defer { OpenRouterConnection.sessionAPIKey = oldKey; OpenRouterFixture.reset() }
        OpenRouterConnection.sessionAPIKey = "tool-fixture"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("openrouter-test-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "Fixture content".write(to: root.appendingPathComponent("fixture.txt"), atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let connection = OpenRouterConnection(session: session)
        defer { connection.stop() }
        OpenRouterFixture.respond = { _, body in
            XCTAssertNotNil(body["tools"])
            let messages = body["messages"] as? [[String: Any]] ?? []
            if messages.last?["role"] as? String == "tool" {
                XCTAssertTrue((messages.last?["content"] as? String ?? "").contains("fixture.txt"))
                let assistant = messages.first { $0["role"] as? String == "assistant" }
                XCTAssertEqual((assistant?["reasoning_details"] as? [[String: Any]])?.first?["data"] as? String, "opaque")
                return (200, #"data: {"choices":[{"delta":{"content":"Found fixture.txt."},"finish_reason":"stop"}]}"# + "\n")
            }
            return (200, #"data: {"choices":[{"delta":{"reasoning_details":[{"type":"reasoning.encrypted","data":"opaque","index":0}],"tool_calls":[{"index":0,"id":"list-call","function":{"name":"list_directory","arguments":"{}"}}]},"finish_reason":"tool_calls"}]}"# + "\n")
        }
        let done = expectation(description: "Tool result and answer")
        var events: [[String: Any]] = []
        connection.onEvent = { event in
            events.append(event)
            if event["method"] as? String == "turn/completed" { done.fulfill() }
        }
        try connection.send(text: "List files", images: [], model: "vendor/fixture", project: root, modelRecord: ["supportsTools": true])
        await fulfillment(of: [done], timeout: 3)
        XCTAssertEqual(completion(events)?["status"] as? String, "completed")
        XCTAssertEqual(OpenRouterFixture.requests.count, 2)
    }

    func testIncompleteResponseFailsAndInterruptDoesNotClaimSuccess() async throws {
        let oldKey = OpenRouterConnection.sessionAPIKey
        defer { OpenRouterConnection.sessionAPIKey = oldKey; OpenRouterFixture.reset() }
        OpenRouterConnection.sessionAPIKey = "fixture"
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        OpenRouterFixture.respond = { _, _ in (200, #"data: {"choices":[{"delta":{"content":"Partial"}}]}"# + "\n") }
        for interrupted in [false, true] {
            let connection = OpenRouterConnection(session: session)
            let done = expectation(description: "Failed or interrupted turn")
            var events: [[String: Any]] = []
            connection.onEvent = { event in
                events.append(event)
                if event["method"] as? String == "turn/completed" { done.fulfill() }
            }
            try connection.send(text: "Hello", images: [], model: "vendor/fixture", project: FileManager.default.temporaryDirectory)
            if interrupted { connection.interrupt() }
            await fulfillment(of: [done], timeout: 3)
            XCTAssertEqual(completion(events)?["status"] as? String, interrupted ? "interrupted" : "failed")
            connection.stop()
        }
    }

    func testTextOnlyModelRejectsImagesBeforeStartingATurn() throws {
        let oldKey = OpenRouterConnection.sessionAPIKey
        defer { OpenRouterConnection.sessionAPIKey = oldKey }
        OpenRouterConnection.sessionAPIKey = "fixture"
        let connection = OpenRouterConnection()
        XCTAssertThrowsError(try connection.send(text: "Look", images: [Data([1])], model: "vendor/text",
            project: FileManager.default.temporaryDirectory, modelRecord: ["supportsImages": false]))
        XCTAssertFalse(connection.isBusy)
        XCTAssertFalse(connection.hasContext)
    }

    func testModelsWithoutToolsReceivePriorToolResultsAsText() {
        let history: [[String: Any]] = [
            ["role": "assistant", "content": "", "tool_calls": [["id": "call", "function": ["name": "list_directory"]]]],
            ["role": "tool", "tool_call_id": "call", "content": "fixture.txt"]
        ]
        let projected = OpenRouterConnection.requestHistory(history, useTools: false)
        XCTAssertNil(projected[0]["tool_calls"])
        XCTAssertFalse((projected[0]["content"] as? String ?? "").isEmpty)
        XCTAssertEqual(projected[1]["role"] as? String, "user")
        XCTAssertTrue((projected[1]["content"] as? String ?? "").contains("fixture.txt"))
        XCTAssertNotNil(OpenRouterConnection.requestHistory(history, useTools: true)[0]["tool_calls"])
    }

    private func completion(_ events: [[String: Any]]) -> [String: Any]? {
        let event = events.last { $0["method"] as? String == "turn/completed" }
        return (event?["params"] as? [String: Any])?["turn"] as? [String: Any]
    }
}

private final class OpenRouterFixture: URLProtocol {
    nonisolated(unsafe) static var respond: ((URLRequest, [String: Any]) -> (Int, String))?
    private static let lock = NSLock()
    nonisolated(unsafe) private static var recorded: [URLRequest] = []
    static var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return recorded }
    static func reset() { lock.lock(); recorded = []; lock.unlock(); respond = nil }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "openrouter.ai" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                data.append(buffer, count: count)
            }
            stream.close()
        }
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        Self.lock.lock(); Self.recorded.append(request); Self.lock.unlock()
        let (status, text) = Self.respond?(request, body) ?? (500, "")
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "text/event-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(text.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
