import Foundation

/// One independent conversation sent through the user's OpenRouter account.
@MainActor
final class OpenRouterConnection {
    static var sessionAPIKey: String?
    /// Shown in Accounts if a saved connection could not be restored.
    static var accountNotice: String?
    static let maximumSteps = 40
    var onEvent: (([String: Any]) -> Void)?
    private let session: URLSession
    private var messages: [[String: Any]] = []
    private var task: Task<Void, Never>?
    private var toolbox: LocalToolbox?
    private var approvals: [String: CheckedContinuation<Bool, Never>] = [:]
    private var activeKey: String?
    private var contextModel: String?
    private(set) var turnID: String?

    init(session: URLSession? = nil) {
        self.session = session ?? URLSession(configuration: OpenRouterClient.configuration())
    }

    static func checkAPIKey(_ key: String, configuration: URLSessionConfiguration = .ephemeral) async throws {
        try await OpenRouterClient.checkAPIKey(key, configuration: configuration)
    }

    static func models(apiKey: String, configuration: URLSessionConfiguration = .ephemeral) async throws -> [[String: Any]] {
        try await OpenRouterClient.models(apiKey: apiKey, configuration: configuration)
    }

    var hasContext: Bool { !messages.isEmpty }
    var isBusy: Bool { task != nil }

    func seed(from history: [StreamRecord]) {
        guard messages.isEmpty else { return }
        for record in history where record.queuedMessageID == nil {
            let text = record.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if record.kind == StreamKind.user.rawValue {
                if text.hasPrefix("{"), text.contains("\"local_image\"") { continue }
                messages.append(["role": "user", "content": text])
            } else if record.kind == StreamKind.prose.rawValue {
                messages.append(["role": "assistant", "content": text])
            }
        }
    }

    func send(text: String, images: [Data], model: String, project: URL, modelRecord: [String: Any]? = nil) throws {
        guard task == nil else { throw CodexConnection.error("OpenRouter is still working. Stop it, or wait for it to finish.") }
        guard let key = Self.sessionAPIKey else {
            throw CodexConnection.error("Connect your OpenRouter API key in Settings before sending a message.")
        }
        try OpenRouterClient.validateKey(key)
        guard !model.isEmpty, model.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else {
            throw CodexConnection.error("Choose an OpenRouter model in the model menu.")
        }
        if !images.isEmpty, modelRecord?["supportsImages"] as? Bool == false {
            throw CodexConnection.error("This OpenRouter model does not accept images. Choose a model with image support.")
        }
        let useTools = modelRecord?["supportsTools"] as? Bool ?? false
        if let contextModel, contextModel != model {
            // Signed reasoning belongs to the model that produced it. Keep the
            // conversation, but never replay those opaque blocks to a new one.
            for index in messages.indices {
                messages[index].removeValue(forKey: "reasoning")
                messages[index].removeValue(forKey: "reasoning_details")
            }
        }
        contextModel = model
        activeKey = key
        messages.append(LocalModelClient.encode(.user(text, images: images), for: .openAI))
        let turn = UUID().uuidString
        turnID = turn
        emit("turn/started", ["turn": ["id": turn]])
        let client = OpenRouterClient(apiKey: key, session: session)
        task = Task { @MainActor [weak self] in
            await self?.run(turn: turn, model: model, project: project, useTools: useTools, client: client)
        }
    }

    private func run(turn: String, model: String, project: URL, useTools: Bool, client: OpenRouterClient) async {
        let toolbox = LocalToolbox(project: project)
        toolbox.emit = { [weak self] method, params in self?.emit(method, params) }
        toolbox.approve = { [weak self] call, summary in await self?.requestApproval(call, summary: summary) ?? false }
        self.toolbox = toolbox
        var outcome: [String: Any] = ["id": turn, "status": "completed"]
        do {
            var answered = false
            for _ in 0..<Self.maximumSteps {
                try Task.checkCancellation()
                let itemID = UUID().uuidString
                let system = LocalModelConnection.systemPrompt(project: project, tools: useTools, onThisMac: false)
                let request = try client.chatRequest(model: model,
                    messages: [["role": "system", "content": system]] + Self.requestHistory(messages, useTools: useTools),
                    tools: useTools ? LocalToolbox.schemas : [])
                let reply = try await client.stream(request,
                    onText: { [weak self] in self?.emit("item/agentMessage/delta", ["itemId": itemID, "delta": $0]) },
                    onReasoning: { [weak self] in self?.emit("item/reasoning/summaryTextDelta", ["itemId": itemID + ":reasoning", "delta": $0]) })
                try Task.checkCancellation()
                // Never execute an unsolicited tool call from a model that was
                // not offered tools, even if a provider returned one anyway.
                guard useTools || reply.content.toolCalls.isEmpty else {
                    throw CodexConnection.error("This OpenRouter model returned an unexpected tool call. Choose a model with tool support.")
                }
                messages.append(reply.message)
                if !reply.content.reasoning.isEmpty {
                    emit("item/completed", ["item": ["id": itemID + ":reasoning", "type": "reasoning", "summary": [reply.content.reasoning]]])
                }
                if !reply.content.text.isEmpty {
                    emit("item/completed", ["item": ["id": itemID, "type": "agentMessage", "text": reply.content.text,
                        "phase": reply.content.toolCalls.isEmpty ? "final_answer" : "commentary"]])
                }
                if reply.content.toolCalls.isEmpty { answered = true; break }
                for call in reply.content.toolCalls {
                    try Task.checkCancellation()
                    let result = await toolbox.run(call)
                    guard turnID == turn else { return }
                    messages.append(LocalModelClient.encode(.tool(callID: call.id, name: call.name, content: result), for: .openAI))
                }
            }
            try Task.checkCancellation()
            if !answered {
                outcome["status"] = "failed"
                outcome["error"] = ["message": "The OpenRouter model used \(Self.maximumSteps) tool steps without finishing. Send a message to continue."]
            }
        } catch is CancellationError {
            outcome["status"] = "interrupted"
        } catch {
            outcome["status"] = Task.isCancelled ? "interrupted" : "failed"
            if !Task.isCancelled { outcome["error"] = ["message": error.localizedDescription] }
        }
        toolbox.stop()
        if self.toolbox === toolbox { self.toolbox = nil }
        guard turnID == turn else { return }
        closeUnfinishedToolCalls()
        cancelApprovals()
        turnID = nil; task = nil
        emit("turn/completed", ["turn": outcome])
        activeKey = nil
    }

    /// Models without function calling can still continue a conversation that
    /// previously used tools, with the results represented as ordinary text.
    static func requestHistory(_ messages: [[String: Any]], useTools: Bool) -> [[String: Any]] {
        guard !useTools else { return messages }
        return messages.map { original in
            var message = original
            if message["role"] as? String == "tool" {
                return ["role": "user", "content": "Result from a tool used earlier in this conversation:\n" + (message["content"] as? String ?? "")]
            }
            if message.removeValue(forKey: "tool_calls") != nil,
               (message["content"] as? String ?? "").isEmpty {
                message["content"] = "I used a tool in this earlier turn."
            }
            return message
        }
    }

    /// Every assistant tool call needs a result before another user message.
    /// An interrupted multi-tool step can leave later calls unexecuted.
    private func closeUnfinishedToolCalls() {
        guard let index = messages.lastIndex(where: { $0["role"] as? String == "assistant" }),
              let calls = messages[index]["tool_calls"] as? [[String: Any]], !calls.isEmpty else { return }
        let answered = Set(messages.dropFirst(index + 1).compactMap { $0["tool_call_id"] as? String })
        for call in calls {
            guard let id = call["id"] as? String, !answered.contains(id) else { continue }
            messages.append(["role": "tool", "tool_call_id": id, "content": "The action was interrupted before a result was available."])
        }
    }

    private func requestApproval(_ call: LocalToolCall, summary: String) async -> Bool {
        guard !Task.isCancelled else { return false }
        let id = "openrouter-" + UUID().uuidString
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                approvals[id] = continuation
                let event: [String: Any] = ["id": id, "method": "local/tool/requestApproval", "_provider": "openrouter",
                    "params": ["tool": call.name, "arguments": call.arguments, "reason": summary]]
                onEvent?(ProviderAPIKeyHTTP.redacting(event, key: activeKey) as? [String: Any] ?? [:])
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.settle(id, approved: false, announce: true) }
        }
    }

    private func settle(_ id: String, approved: Bool, announce: Bool) {
        guard let continuation = approvals.removeValue(forKey: id) else { return }
        continuation.resume(returning: approved)
        if announce { emit("serverRequest/resolved", ["requestId": id]) }
    }

    private func cancelApprovals() {
        for id in Array(approvals.keys) { settle(id, approved: false, announce: true) }
    }

    func respond(_ id: String, result: [String: Any]) throws {
        guard approvals[id] != nil else { throw CodexConnection.error("This request is no longer pending.") }
        settle(id, approved: result["decision"] as? String == "accept", announce: false)
    }

    func interrupt() {
        toolbox?.stop()
        cancelApprovals()
        task?.cancel()
    }

    func stop() {
        toolbox?.stop()
        task?.cancel(); task = nil; turnID = nil
        cancelApprovals()
        messages = []
        contextModel = nil
        activeKey = nil
    }

    private func emit(_ method: String, _ params: [String: Any]) {
        let event: [String: Any] = ["method": method, "params": params, "_provider": "openrouter"]
        onEvent?(ProviderAPIKeyHTTP.redacting(event, key: activeKey) as? [String: Any] ?? [:])
    }
}
