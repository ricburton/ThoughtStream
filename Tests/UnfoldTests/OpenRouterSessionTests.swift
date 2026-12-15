import XCTest
@testable import ThoughtStream

@MainActor
final class OpenRouterSessionTests: XCTestCase {
    func testQueueRequiresAnExplicitModelBeforeAcceptingTheDraft() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = Session(project: root, storageRoot: root, provider: .openrouter)
        defer { session.stop() }
        XCTAssertThrowsError(try session.enqueueChat("Keep my draft", attachments: [],
            settings: InferenceSettings(model: "", effort: "default", tier: "default"))) {
            XCTAssertTrue($0.localizedDescription.contains("Choose an OpenRouter model"))
        }
        XCTAssertTrue(session.outbox.messages.isEmpty)
        XCTAssertTrue(session.history.isEmpty)
    }

    func testConnectUsesDirectTransportWithoutLaunchingCLIOrChangingModel() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let previous = OpenRouterConnection.sessionAPIKey
        OpenRouterConnection.sessionAPIKey = "session-fixture"
        defer { OpenRouterConnection.sessionAPIKey = previous; OpenRouterSessionFixture.reset() }
        let network = networkSession()
        defer { network.invalidateAndCancel() }
        let session = Session(project: root, storageRoot: root, provider: .openrouter)
        defer { session.stop() }
        let settings = InferenceSettings(model: "vendor/chosen", effort: "default", tier: "default")
        session.setInferenceSettings(settings)
        var transportCount = 0
        session.makeOpenRouterConnection = {
            transportCount += 1
            return OpenRouterConnection(session: network)
        }
        session.onModels = { _ in XCTFail("Connecting must not replace the account's discovered catalog") }
        try await session.connect(root.appendingPathComponent("nonexistent-cli"))
        try await session.connect(root.appendingPathComponent("another-nonexistent-cli"))
        XCTAssertTrue(session.ready)
        XCTAssertNil(session.client)
        XCTAssertNil(session.thread)
        XCTAssertEqual(transportCount, 1)
        XCTAssertEqual(session.inferenceSettings, settings)
        XCTAssertTrue(OpenRouterSessionFixture.bodies.isEmpty, "Readiness must not send a paid prompt")
    }

    func testMissingKeyPreventsConnectAndSendWithoutLosingTheDraftSelection() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let previous = OpenRouterConnection.sessionAPIKey
        OpenRouterConnection.sessionAPIKey = nil
        defer { OpenRouterConnection.sessionAPIKey = previous }
        let session = Session(project: root, storageRoot: root, provider: .openrouter)
        defer { session.stop() }
        let selected = InferenceSettings(model: "vendor/chosen", effort: "default", tier: "default")
        session.setInferenceSettings(selected)
        session.makeOpenRouterConnection = {
            XCTFail("Missing credentials must not create a transport")
            return OpenRouterConnection()
        }
        do {
            try await session.connect(root.appendingPathComponent("nonexistent-cli"))
            XCTFail("Missing key must fail")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Settings")) }
        do {
            try await session.send("Do not submit this")
            XCTFail("Missing key must prevent sending")
        } catch { XCTAssertTrue(error.localizedDescription.contains("OpenRouter")) }
        let authenticated = try await session.isAuthenticated()
        XCTAssertFalse(authenticated)
        XCTAssertFalse(session.ready)
        XCTAssertNil(session.turn)
        XCTAssertEqual(session.inferenceSettings, selected)
        XCTAssertTrue(session.history.isEmpty)
    }

    func testChatsKeepIndependentModelsAndConversationHistories() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let previous = OpenRouterConnection.sessionAPIKey
        OpenRouterConnection.sessionAPIKey = "session-fixture"
        defer { OpenRouterConnection.sessionAPIKey = previous; OpenRouterSessionFixture.reset() }
        let network = networkSession()
        defer { network.invalidateAndCancel() }
        let first = Session(project: root, storageRoot: root, provider: .openrouter)
        let second = Session(project: root, storageRoot: root, provider: .openrouter)
        defer { first.stop(); second.stop() }
        for (session, model) in [(first, "vendor/first"), (second, "vendor/second")] {
            session.setInferenceSettings(InferenceSettings(model: model, effort: "default", tier: "default"))
            session.makeOpenRouterConnection = { OpenRouterConnection(session: network) }
            session.openRouterModelRecord = { _ in ["supportsTools": false, "supportsImages": false] }
        }
        try await first.send("First chat")
        try await second.send("Second chat")
        try await waitUntil { first.turn == nil && second.turn == nil }
        try await first.send("Follow up in first")
        try await waitUntil { first.turn == nil }
        let bodies = OpenRouterSessionFixture.bodies
        XCTAssertEqual(bodies.count, 3)
        let firstBodies = bodies.filter { $0["model"] as? String == "vendor/first" }
        let secondBody = try XCTUnwrap(bodies.first { $0["model"] as? String == "vendor/second" })
        XCTAssertEqual(firstBodies.count, 2)
        XCTAssertEqual(userTexts(try XCTUnwrap(firstBodies.last)), ["First chat", "Follow up in first"])
        XCTAssertEqual(userTexts(secondBody), ["Second chat"])
        XCTAssertEqual(first.inferenceSettings.model, "vendor/first")
        XCTAssertEqual(second.inferenceSettings.model, "vendor/second")
        XCTAssertEqual(first.history.filter { $0.kind == StreamKind.user.rawValue }.map(\.text), ["First chat", "Follow up in first"])
        XCTAssertEqual(second.history.filter { $0.kind == StreamKind.user.rawValue }.map(\.text), ["Second chat"])
        XCTAssertTrue(first.history.contains { $0.isFinalResponse == true })
        XCTAssertTrue(second.history.contains { $0.isFinalResponse == true })
        first.stop()
        let reopened = Session(project: root, id: first.id, storageRoot: root, provider: .openrouter)
        defer { reopened.stop() }
        XCTAssertEqual(reopened.inferenceSettings.model, "vendor/first")
    }

    func testForkPreservesProviderAndSettingsThenSeedsHistoryForItsOwnTransport() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let previous = OpenRouterConnection.sessionAPIKey
        OpenRouterConnection.sessionAPIKey = "session-fixture"
        defer { OpenRouterConnection.sessionAPIKey = previous; OpenRouterSessionFixture.reset() }
        let source = Session(project: root, title: "Source", storageRoot: root, provider: .openrouter)
        defer { source.stop() }
        let selected = InferenceSettings(model: "vendor/forked", effort: "default", tier: "default")
        source.setInferenceSettings(selected)
        source.report(.user, "Remember this context")
        source.report(.prose, "I remember")
        let originalHistory = source.history
        let fork = try await source.fork()
        defer { fork.stop() }
        XCTAssertEqual(fork.provider, .openrouter)
        XCTAssertEqual(fork.inferenceSettings, selected)
        XCTAssertEqual(fork.history, originalHistory)
        XCTAssertNotEqual(fork.id, source.id)
        let network = networkSession()
        defer { network.invalidateAndCancel() }
        fork.makeOpenRouterConnection = { OpenRouterConnection(session: network) }
        fork.openRouterModelRecord = { _ in ["supportsTools": false] }
        try await fork.send("Continue the branch")
        try await waitUntil { fork.turn == nil }
        let body = try XCTUnwrap(OpenRouterSessionFixture.bodies.first)
        XCTAssertEqual(body["model"] as? String, "vendor/forked")
        XCTAssertEqual(userTexts(body), ["Remember this context", "Continue the branch"])
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertTrue(messages.contains { $0["role"] as? String == "assistant" && $0["content"] as? String == "I remember" })
        XCTAssertEqual(source.history, originalHistory)
        XCTAssertFalse(source.ready)
    }

    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("OpenRouterSessionTests-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func networkSession() -> URLSession {
        OpenRouterSessionFixture.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OpenRouterSessionFixture.self]
        return URLSession(configuration: configuration)
    }

    private func userTexts(_ body: [String: Any]) -> [String] {
        (body["messages"] as? [[String: Any]] ?? []).filter { $0["role"] as? String == "user" }
            .compactMap { $0["content"] as? String }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition(), "OpenRouter fixture did not finish")
    }
}

private final class OpenRouterSessionFixture: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var recorded: [[String: Any]] = []
    static var bodies: [[String: Any]] { lock.lock(); defer { lock.unlock() }; return recorded }
    static func reset() { lock.lock(); defer { lock.unlock() }; recorded = [] }

    override class func canInit(with request: URLRequest) -> Bool { true }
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
        Self.lock.lock(); Self.recorded.append(body); Self.lock.unlock()
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/event-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let event = #"data: {"choices":[{"delta":{"content":"Fixture response"},"finish_reason":"stop"}]}"# + "\n\ndata: [DONE]\n\n"
        client?.urlProtocol(self, didLoad: Data(event.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
