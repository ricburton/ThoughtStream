import AppKit

@MainActor
final class Session {
    let id: UUID
    let project: URL
    var provider: AgentProvider {
        didSet {
            if provider != oldValue { storedInferenceSettings = nil; recoveredInferenceSettings = true }
        }
    }
    private var storedInferenceSettings: InferenceSettings?
    private var recoveredInferenceSettings = false
    /// The selection belongs to this conversation, including unsent changes.
    var inferenceSettings: InferenceSettings {
        if let storedInferenceSettings { return storedInferenceSettings }
        if !recoveredInferenceSettings {
            recoveredInferenceSettings = true
            let recovered = persistence.sync {
                SessionInferenceHistory.latest(in: folder.appendingPathComponent("protocol.jsonl"), provider: provider)
            }
            if let recovered { storedInferenceSettings = recovered; save(); return recovered }
        }
        return InferenceSettings.load(provider: provider)
    }
    var hasConversationModelChoice: Bool { storedInferenceSettings != nil || hasStartedConversation }

    func setInferenceSettings(_ settings: InferenceSettings) {
        storedInferenceSettings = settings
        recoveredInferenceSettings = true
        save()
    }
    var forkSource: String?
    private var claude: ClaudeConnection?
    private var claudeSettings: InferenceSettings?
    private var gemini: GeminiConnection?
    private var geminiExecutable: URL?
    private var grok: GrokConnection?
    private var grokExecutable: URL?
    private var local: LocalModelConnection?
    private var openrouter: OpenRouterConnection?
    var makeOpenRouterConnection: () -> OpenRouterConnection = { OpenRouterConnection() }
    var openRouterModelRecord: (String) -> [String: Any]? = { model in
        InferenceSettings.modelRecord(for: model, in: ModelCatalog().models(for: .openrouter))
    }
    /// Finds and starts local runtimes. Replaced in tests.
    var localModels = LocalModelRegistry.shared
    var makeLocalConnection: () -> LocalModelConnection = { LocalModelConnection() }
    var title: String
    var sidebarSummary: String?
    var sidebarSummaryFingerprint: String?
    var sidebarTitle: String { sidebarSummary ?? title }
    var thread: String?
    var turn: String?
    var client: CodexConnection?
    var ready = false
    private(set) var needsHistory: Bool
    /// The app quit or crashed while this chat's turn was still running.
    private(set) var turnWasInterrupted: Bool
    private var historyLoad: Task<Void, Error>?
    var onStatus: ((String) -> Void)?
    var onRequest: ((Any, String, [String: Any]) -> Void)?
    var onModels: (([[String: Any]]) -> Void)?
    private(set) var codexModels: [[String: Any]] = []
    private var serviceTierWarning: String?
    /// A used-up allowance already reported for the running turn. The runtime
    /// sends it as an error and again as the reason the turn failed.
    private var reportedTurnError: String?
    private var usageResetTask: Task<Void, Never>?
    var recoverCodexUsage: (CodexConnection) async throws -> String? = { client in
        try await CodexUsageReset.shared.recover { try await client.request($0, $1) }
    }

    /// Redeem at most one saved reset after a terminal allowance error. Never
    /// replay the failed turn: it may already have changed files or run tools.
    func checkUsageReset(after error: [String: Any]) {
        guard provider == .codex, ready, let client, usageResetTask == nil,
              error["codexErrorInfo"] as? String == "usageLimitExceeded" ||
                UsageLimitNotice.matches(error["message"] as? String ?? "") else { return }
        let generation = connectionGeneration
        let revision = turnRevision
        usageResetTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.usageResetTask = nil }
            do {
                let message = try await self.recoverCodexUsage(client)
                guard !Task.isCancelled, self.connectionGeneration == generation, self.provider == .codex else { return }
                if let message {
                    self.report(.system, CodexUsageReset.noticePrefix + message)
                    if self.turnRevision == revision { self.onStatus?(message) }
                }
            } catch {
                guard !Task.isCancelled, self.connectionGeneration == generation, self.provider == .codex else { return }
                self.report(.system, CodexUsageReset.noticePrefix + "Could not confirm a reset. Check https://chatgpt.com/settings/usage. " + error.localizedDescription)
            }
        }
    }

    /// Retry transient discovery failures, then use the fastest advertised tier
    /// without changing the requested model or reasoning effort.
    private func confirmedCodexSettings(_ requested: InferenceSettings, using runtime: CodexConnection,
                                        refresh: Bool) async throws -> InferenceSettings {
        var settings = requested
        if settings.tier == "priority" { settings.tier = "fast" }
        guard settings.tier != "default" else { return settings }
        for attempt in 0..<3 {
            try Task.checkCancellation()
            if refresh || attempt > 0 {
                onStatus?("Checking \(settings.tier.capitalized) availability…")
                codexModels = try await runtime.listModels()
                onModels?(codexModels)
            }
            if InferenceSettings.codexTiers(for: settings.model, in: codexModels).contains(settings.tier) {
                return settings
            }
        }
        if codexModels.contains(where: { ($0["model"] as? String ?? $0["id"] as? String) == settings.model }) {
            let fallback = settings.resolvingCodexTier(in: codexModels).tier
            let requestedTier = settings.tier
            settings.tier = fallback
            onStatus?("\(requestedTier.capitalized) unavailable · using \(fallback == "default" ? "Standard" : "Fast")")
            return settings
        }
        throw CodexConnection.error("Could not load availability for \(settings.displayName). Your message is saved; retry when connected.")
    }
    var onRequestResolved: ((String) -> Void)?
    /// A disconnected turn may still be running in the persistent runtime.
    /// Wait until reconnection establishes its state before changing credentials.
    var canChangeAccount: Bool {
        !connecting && turn == nil && !turnWasInterrupted && queueWorker == nil &&
        !reconnectRequested && reconnectTask == nil
    }
    private var connecting = false
    private struct PaneReference { weak var value: StreamPane? }
    private var panes: [PaneReference] = []
    var isDisplayedInMultiplePanes: Bool { panes.compactMap(\.value).count > 1 }
    private var streamed: [String: String] = [:]
    private var finalResponse: StreamRecord?
    private var requests = Set<String>()
    private var residentFeed = FeedBuffer()
    private(set) var isHistoryLoaded = false
    private var restoredLocalHistory = false
    /// Bytes of the protocol log whose outcomes the saved history already holds.
    /// Later launches read only what was logged after this point.
    private var protocolRecoveredThrough: UInt64 = 0
    /// The log's length as this session knows it: its size when first read,
    /// plus everything this session has written since.
    private var protocolLength: UInt64?
    /// False while a long log is still being read off the main thread.
    private var protocolOutcomesCurrent = false
    private var protocolRecovery: Task<Void, Never>?
    /// Logs up to this size are read while opening the chat; longer ones afterwards.
    private static let inlineProtocolRecoveryLimit: UInt64 = 8 * 1024 * 1024
    private var savedLastActivity: Date?
    private var savedConversationActivity: Date?
    private(set) var lastHistoryAccess = Date()
    // Several chats can be read within the same clock tick. Session is
    // main-actor isolated, so this sequence orders those reads across chats.
    private static var historySequence: UInt64 = 0
    private(set) var historyAccessOrder: UInt64 = 0
    private func recordHistoryAccess() {
        lastHistoryAccess = Date()
        Self.historySequence &+= 1
        historyAccessOrder = Self.historySequence
    }
    private var lastRuntimeActivity = Date()
    // Yield the buffer in place: streaming must not copy the entire transcript.
    private var feed: FeedBuffer {
        _read { loadLocalHistory(); yield residentFeed }
        _modify { loadLocalHistory(); yield &residentFeed }
    }
    var history: [StreamRecord] { recordHistoryAccess(); return outbox.decorate(feed.records) }
    /// The resident records, without counting as a read. Background work such
    /// as naming chats must not keep an idle chat's history and runtime alive.
    var residentHistory: [StreamRecord] { outbox.decorate(residentFeed.records) }
    /// Undecorated, so sorting chats doesn't rebuild every transcript.
    var lastActivity: Date? { isHistoryLoaded ? residentFeed.records.last?.time : savedLastActivity }
    /// Startup and connection bookkeeping should not make an old chat look new.
    var lastConversationActivity: Date? {
        isHistoryLoaded ? residentFeed.records.last { $0.kind == StreamKind.user.rawValue || $0.kind == StreamKind.prose.rawValue }?.time : savedConversationActivity
    }
    let outbox: MessageOutbox
    var queueWorker: Task<Void, Never>?
    var queueRetry: Task<Void, Never>?
    var queueConnection: (() async throws -> Void)?
    var queueNetworkObserver: NSObjectProtocol?
    /// Consecutive unsuccessful pushes; sets the delay before the next one.
    var queueAttempt = 0
    /// The queued message that opened the running turn. If that turn fails on
    /// the connection before any model output, the message is sent again.
    var resendCandidate: QueuedChat?
    var turnHadActivity = false
    /// The last "still waiting" status shown, so a waiting queue does not
    /// refresh the whole window on every poke at the link.
    var queueWaitStatus: String?
    private var queueJournalChecked = Set<UUID>()
    var queueConnectivity = ConnectivityMonitor.shared
    /// Diagnostic compatibility accessor; the complete log lives only on disk.
    var protocolEvents: [[String: Any]] { protocolSnapshot() }
    private let folder: URL
    private let historyStore: ConversationStore
    /// One serial queue for every session: reopening a folder drains any
    /// pending writes from an earlier instance before reading it.
    private static var persistenceQueues: [String: DispatchQueue] = [:]
    /// One serial queue per conversation folder. Reopening a folder still
    /// drains an earlier instance's writes before reading it, and one chat's
    /// large checkpoint no longer holds up opening another.
    private static func persistenceQueue(for folder: URL) -> DispatchQueue {
        let key = folder.standardizedFileURL.path
        if let queue = persistenceQueues[key] { return queue }
        let queue = DispatchQueue(label: "app.unfold.persistence", qos: .utility)
        persistenceQueues[key] = queue
        return queue
    }
    private let persistence: DispatchQueue
    private var pendingProtocol = Data()
    private var protocolFlushScheduled = false
    private var intentionalStop = false
    var reconnectTask: Task<Void, Never>?
    var reconnectRequested = false
    private var turnRevision = 0
    private var connectionGeneration = UUID()

    init(project: URL, id: UUID = UUID(), title: String = "New chat", thread: String? = nil, storageRoot: URL? = nil, needsHistory: Bool = false, provider: AgentProvider = .codex, forkSource: String? = nil, turnWasInterrupted: Bool = false, deferHistory: Bool = false, restoredMetadata: Data? = nil) {
        self.project = project; self.id = id; self.title = title; self.thread = thread
        self.turnWasInterrupted = turnWasInterrupted
        self.provider = provider; self.forkSource = forkSource
        self.needsHistory = needsHistory
        folder = (storageRoot ?? Self.base).appendingPathComponent(id.uuidString, isDirectory: true)
        persistence = Self.persistenceQueue(for: folder)
        historyStore = ConversationStore(folder: folder)
        outbox = MessageOutbox(url: folder.appendingPathComponent("outbox.json"))
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let metadata = restoredMetadata ?? persistence.sync(execute: { ConversationStore.metadata(in: folder, includingActivity: true) }),
           let json = try? JSONSerialization.jsonObject(with: metadata) as? [String: Any] {
            protocolRecoveredThrough = (json["protocolRecoveredThrough"] as? NSNumber)?.uint64Value ?? 0
            savedLastActivity = (json["lastActivity"] as? Double).map(Date.init(timeIntervalSince1970:))
            savedConversationActivity = (json["lastConversationActivity"] as? Double).map(Date.init(timeIntervalSince1970:))
            sidebarSummary = (json["sidebarSummary"] as? String).flatMap(ChatThreadSummary.clean)
            if sidebarSummary != nil { sidebarSummaryFingerprint = json["sidebarSummaryFingerprint"] as? String }
            if let settings = json["inferenceSettings"] as? [String: Any],
               let data = try? JSONSerialization.data(withJSONObject: settings) {
                storedInferenceSettings = try? JSONDecoder().decode(InferenceSettings.self, from: data)
            }
        }
        if storedInferenceSettings == nil, let message = outbox.messages.last {
            storedInferenceSettings = InferenceSettings(model: message.model, effort: message.effort, tier: message.tier)
        }
        // Legacy metadata has no activity dates. Use a local timestamp until
        // this chat is opened; never read its full transcript just to sort tabs.
        if savedLastActivity == nil {
            savedLastActivity = (try? folder.appendingPathComponent("history-v1.json").resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        }
        if savedConversationActivity == nil, thread != nil { savedConversationActivity = savedLastActivity }
        if !deferHistory || !outbox.messages.isEmpty { loadLocalHistory() }
    }

    func loadLocalHistory() {
        guard !isHistoryLoaded else { return }
        isHistoryLoaded = true
        recordHistoryAccess()
        let store = historyStore
        let loaded = persistence.sync { store.load() }
        let cancelled = (try? outbox.removeLegacyRestartPrompts()) ?? []
        feed = FeedBuffer(loaded.filter { record in
            !MessageOutbox.isLegacyRestartRecord(record) &&
            !cancelled.contains(where: { record.itemID == $0 || record.itemID?.hasPrefix($0 + ":") == true })
        })
        restoreQueuedRecords()
        // Only completed items are needed to restore outcomes. Skip parsing the
        // (much larger) stream of deltas for every saved chat at launch.
        var recovered = false
        if !restoredLocalHistory {
            restoredLocalHistory = true
            recovered = recoverProtocolOutcomes()
        }
        // A saved running event does not prove the process survived a crash.
        settleRunningCommands(as: .unknown)
        if store.needsCheckpoint || recovered || feed.records != loaded { save() }
        if outbox.messages.contains(where: { $0.state == .delivered }) { try? commitDeliveredQueueRecords() }
    }
    static var base: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("UnfoldNative/Sessions", isDirectory: true) }
    var storageRoot: URL { folder.deletingLastPathComponent() }
    static func restored(from root: URL? = nil) -> [Session] {
        let root = root ?? base
        return ((try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []).compactMap { url in
            autoreleasepool { () -> Session? in
            guard let data = ConversationStore.metadata(in: url, includingActivity: true), let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let raw = json["id"] as? String, let id = UUID(uuidString: raw), let project = json["project"] as? String else { return nil }
            let projectURL = URL(fileURLWithPath: project)
            let thread = json["thread"] as? String
            let needsHistory = json["needsHistory"] as? Bool ?? false
            let forkSource = json["forkSource"] as? String
            let hasStarted = thread != nil || forkSource != nil || needsHistory || json["lastConversationActivity"] != nil
            guard !shouldHideRestoredSession(project: projectURL, hasStartedConversation: hasStarted) else { return nil }
            return Session(project: projectURL, id: id, title: json["title"] as? String ?? "Session", thread: thread, storageRoot: root, needsHistory: needsHistory, provider: AgentProvider(rawValue: json["provider"] as? String ?? "") ?? .codex, forkSource: forkSource, turnWasInterrupted: json["turnInFlight"] as? Bool ?? legacyTurnInFlight(in: url), deferHistory: true, restoredMetadata: data)
            }
        }.sorted { $0.lastActivity ?? .distantPast > $1.lastActivity ?? .distantPast }
    }
    /// Chats saved before the marker existed: a recent protocol log whose last
    /// turn event is a start means the app quit mid-turn.
    nonisolated static func legacyTurnInFlight(in folder: URL) -> Bool {
        let url = folder.appendingPathComponent("protocol.jsonl")
        guard let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
              Date().timeIntervalSince(modified) < 30 * 60,
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 512_000 ? size - 512_000 : 0)
        guard let tail = try? handle.readToEnd() else { return false }
        // JSONSerialization escapes slashes; accept either spelling.
        func last(_ event: String) -> Int {
            [#""method":"turn/"#, #""method":"turn\/"#].compactMap { tail.range(of: Data(($0 + event + "\"").utf8), options: .backwards)?.lowerBound }.max() ?? -1
        }
        let started = last("started")
        return started >= 0 && started > last("completed")
    }
    /// Returns false when the pane already showed exactly this chat and was left as it is.
    @discardableResult
    func attach(_ pane: StreamPane) -> Bool {
        panes.removeAll { $0.value == nil || $0.value === pane }; panes.append(PaneReference(value: pane)); pane.projectDirectory = project
        let records = history
        // A pane returning to a chat it still shows keeps its rows, images and reading position.
        guard !pane.isShowing(records) else { return false }
        pane.replace(records); return true
    }
    func detach(_ pane: StreamPane) { panes.removeAll { $0.value == nil || $0.value === pane } }

    /// Visible chats, work in flight, and queued messages always stay resident.
    var canReleaseHistory: Bool {
        panes.allSatisfy { $0.value == nil } && turn == nil && !turnWasInterrupted &&
        !connecting && historyLoad == nil && queueWorker == nil && queueRetry == nil &&
        reconnectTask == nil && !reconnectRequested && outbox.messages.isEmpty && requests.isEmpty
    }

    var residentHistoryBytes: Int {
        guard isHistoryLoaded else { return 0 }
        return residentFeed.records.reduce(0) { $0 + $1.text.utf8.count + 256 }
    }

    @discardableResult
    func releaseHistory() -> Bool {
        guard isHistoryLoaded, canReleaseHistory else { return false }
        // A queued checkpoint owns its snapshot until it is durable. The journal
        // already owns every mutation, so releasing this copy loses no history.
        savedLastActivity = lastActivity
        savedConversationActivity = lastConversationActivity
        residentFeed = FeedBuffer()
        streamed.removeAll(); finalResponse = nil
        isHistoryLoaded = false
        return true
    }

    /// Keep warm connections while switching tabs, but not indefinitely.
    /// This never interrupts a running turn or an unresolved queued submission.
    func suspendIdleRuntime(now: Date = Date()) {
        guard canReleaseHistory, now.timeIntervalSince(max(lastRuntimeActivity, lastHistoryAccess)) >= 300,
              client != nil || claude != nil || local != nil || openrouter != nil else { return }
        intentionalStop = true
        connectionGeneration = UUID()
        let runtime = client; client = nil
        runtime?.stop(terminateRuntime: true)
        claude?.stop(); claude = nil; claudeSettings = nil
        local?.stop(); local = nil
        openrouter?.stop(); openrouter = nil
        ready = false
        flushProtocol()
    }
    func restoreQueuedRecords() {
        let existing = Set(feed.records.compactMap(\.itemID))
        for message in outbox.messages {
            for record in message.records where !existing.contains(record.itemID ?? "") {
                feed.append(record, merging: false)
            }
        }
    }

    func wasQueuedSteerRejected(_ message: QueuedChat) async -> Bool {
        guard [.codex, .ergo].contains(provider), message.state == .uncertain, (message.attempts ?? 1) == 1,
              let expectedTurn = message.expectedTurn, let thread,
              queueJournalChecked.insert(message.id).inserted else { return false }
        let url = folder.appendingPathComponent("protocol.jsonl")
        return await Task.detached(priority: .utility) {
            QueueSubmissionJournal.rejectedSteer(in: url, thread: thread, expectedTurn: expectedTurn,
                                                text: message.text, imagePaths: message.attachments.map(\.path), createdAt: message.createdAt)
        }.value
    }
    func refreshQueuePresentation() {
        panes.forEach { $0.value?.updateQueuePresentation(outbox, records: feed.records) }
        save()
    }
    func removeDuplicateQueuedReceipt(_ receiptID: String) {
        feed = FeedBuffer(feed.records.filter { !($0.kind == StreamKind.user.rawValue && $0.itemID == receiptID) })
    }
    func commitDeliveredQueueRecords() throws {
        // Journal the accepted prompt before removing its crash-recovery copy.
        let records = history
        try historyStore.append(.init(replacement: records))
        try outbox.removeDelivered()
    }
    /// Remove a withdrawn message's bubble (and its attachments) from the feed.
    func removeQueuedRecords(_ message: QueuedChat) {
        let prefix = message.itemID
        let remaining = feed.records.filter { !($0.itemID == prefix || $0.itemID?.hasPrefix(prefix + ":") == true) }
        guard remaining.count != feed.records.count else { refreshQueuePresentation(); return }
        persistMutation(.init(replacement: remaining))
        feed = FeedBuffer(remaining)
        let decorated = history
        panes.forEach { $0.value?.replace(decorated) }
        save()
    }
    func appendQueuedChat(_ message: QueuedChat) {
        if title == "New chat" { title = String((message.text.isEmpty ? message.attachments.first?.name ?? "Image chat" : message.text).prefix(50)) }
        for record in message.records {
            persistMutation(.init(record: record, merging: false))
            feed.append(record, merging: false)
            let decorated = outbox.decorate([record])[0]
            panes.forEach { $0.value?.append(decorated, item: decorated.itemID) }
        }
        save()
    }
    func report(_ kind: StreamKind, _ text: String, language: String? = nil, item: String? = nil, delta: Bool = false, command: CommandActivity? = nil) {
        let record = StreamRecord(kind: kind.rawValue, text: text, language: language, itemID: item, command: command)
        if turn != nil, [.prose, .image, .reasoning, .command, .code, .output, .change, .tool].contains(kind) { turnHadActivity = true }
        persistMutation(.init(record: record, merging: delta))
        feed.append(record, merging: delta)
        panes.forEach { $0.value?.append(record, item: item, delta: delta) }
        scheduleSave()
    }
    private var saveScheduled = false
    private func scheduleSave() {
        guard !saveScheduled else { return }; saveScheduled = true
        // Deltas are journaled immediately. A checkpoint every five seconds
        // bounds recovery work without repeatedly encoding a long chat.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self else { return }
            self.saveScheduled = false
            if self.isHistoryLoaded { self.save() }
        }
    }
    func save() {
        var meta: [String: Any] = ["id": id.uuidString, "project": project.path, "title": title, "thread": thread as Any? ?? NSNull(), "needsHistory": needsHistory, "provider": provider.rawValue, "forkSource": forkSource as Any? ?? NSNull(), "turnInFlight": turn != nil || turnWasInterrupted]
        meta["lastActivity"] = lastActivity?.timeIntervalSince1970
        meta["lastConversationActivity"] = lastConversationActivity?.timeIntervalSince1970
        meta["sidebarSummary"] = sidebarSummary
        meta["sidebarSummaryFingerprint"] = sidebarSummaryFingerprint
        // After a turn that ended properly the saved history holds every outcome
        // logged so far. One cut short keeps its events for the next read.
        if isHistoryLoaded, turn == nil, finalResponse == nil, !turnWasInterrupted, protocolOutcomesCurrent, let protocolLength {
            protocolRecoveredThrough = max(protocolRecoveredThrough, protocolLength + UInt64(pendingProtocol.count))
        }
        if protocolRecoveredThrough > 0 { meta["protocolRecoveredThrough"] = NSNumber(value: protocolRecoveredThrough) }
        if let settings = storedInferenceSettings {
            meta["inferenceSettings"] = ["model": settings.model, "effort": settings.effort, "tier": settings.tier]
        }
        do {
            let metadata = try JSONSerialization.data(withJSONObject: meta)
            // Changing metadata or quitting must never hydrate a closed chat
            // or checkpoint an empty buffer over its saved conversation.
            guard isHistoryLoaded else {
                try historyStore.append(.init(metadata: metadata), synchronize: false)
                return
            }
            let records = outbox.decorate(residentFeed.records), store = historyStore
            // The checkpoint and journal must share one ordering: capture the
            // records and the journal offset together, so an older snapshot
            // cannot skip newer deltas. Encoding and writing happen off-main.
            let offset = try store.prepareCheckpoint(metadata: metadata, records: records)
            store.enqueueCheckpoint(metadata: metadata, records: records, journalOffset: offset, on: persistence) { [weak self] error in
                Self.reportPersistenceFailure(error, to: self)
            }
        } catch { onStatus?("History could not be saved: \(error.localizedDescription)") }
    }
    private func persistMutation(_ change: ConversationStore.Mutation) {
        // Hydrate before journaling: otherwise the initial replay would already
        // contain this mutation and the caller would apply it a second time.
        loadLocalHistory()
        // Written before the change is published, so an app crash cannot lose
        // it. Streaming deltas arrive many times per second; skip the per-line
        // fsync and leave flushing to the kernel.
        do { try historyStore.append(change, synchronize: false) }
        catch { onStatus?("History could not be saved: \(error.localizedDescription)") }
    }
    private nonisolated static func reportPersistenceFailure(_ error: Error, to session: Session?) {
        let message = "History could not be saved: \(error.localizedDescription)"
        DispatchQueue.main.async { MainActor.assumeIsolated { session?.onStatus?(message) } }
    }
    private func flushProtocol() {
        protocolFlushScheduled = false
        guard !pendingProtocol.isEmpty else { return }
        let data = pendingProtocol; pendingProtocol = Data()
        if let length = protocolLength { protocolLength = length + UInt64(data.count) }
        let url = folder.appendingPathComponent("protocol.jsonl")
        persistence.async {
            if !FileManager.default.fileExists(atPath: url.path) {
                _ = FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            defer { try? handle.close() }
            _ = try? handle.seekToEnd(); try? handle.write(contentsOf: data)
        }
    }

    /// Claude's transcript file as it was when this chat last took it in.
    private var claudeHistoryStamp: ClaudeHistory.Stamp?

    func loadClaudeHistory(refresh: Bool = false) async throws {
        guard provider == .claude, needsHistory || refresh, let thread else { return }
        let project = project
        // An unchanged file holds nothing new: skip reading and merging it again.
        let known = needsHistory ? nil : claudeHistoryStamp
        let read = try await Task.detached { () -> (records: [StreamRecord], stamp: ClaudeHistory.Stamp?)? in
            let stamp = ClaudeHistory.stamp(thread, project: project)
            if let known, stamp == known { return nil }
            return (try ClaudeHistory.transcript(thread, project: project), stamp)
        }.value
        try Task.checkCancellation()
        guard let read else { return }
        // A read that arrives during a turn is not merged, so it is not remembered.
        let merges = turn == nil
        reconcileHistory(read.records)
        if merges { claudeHistoryStamp = read.stamp }
    }

    func loadHistory(using history: ProjectHistory, refresh: Bool = false) async throws {
        guard needsHistory || refresh, [.codex, .ergo].contains(provider), let thread else { return }
        if let historyLoad { return try await historyLoad.value }
        let task = Task { @MainActor in
            let records = try await history.transcript(thread)
            try Task.checkCancellation()
            reconcileHistory(records)
        }
        historyLoad = task
        defer { historyLoad = nil }
        try await task.value
    }

    /// Search imports already-local transcripts without starting a provider runtime.
    func importSearchHistory(_ records: [StreamRecord]) {
        reconcileHistory(records)
    }

    private func reconcileHistory(_ records: [StreamRecord]) {
        // A request may finish after a new turn starts. Defer reconciliation
        // rather than overwriting a live stream with an older provider read.
        guard turn == nil else { return }
        let current = history
        let merged = HistoryReconciliation.merge(local: current, remote: records.filter { !MessageOutbox.isLegacyRestartRecord($0) })
        // Reselecting a tab refreshes from the provider. Most reads change
        // nothing; don't journal and redraw a full copy of the transcript.
        if merged == current {
            if needsHistory { needsHistory = false; save() }
            return
        }
        persistMutation(.init(replacement: merged))
        feed = FeedBuffer(merged); needsHistory = false
        panes.forEach { $0.value?.replace(merged) }
        save()
    }

    func connect(_ executable: URL, persistentRuntime: Bool = true) async throws {
        if ready { return }
        if provider == .openrouter { try connectOpenRouter(); return }
        if provider == .gemini {
            let connection = GeminiConnection()
            connection.onEvent = { [weak self] in self?.receive($0) }
            connection.onSession = { [weak self] in self?.thread = $0; self?.save() }
            gemini = connection; geminiExecutable = executable
            intentionalStop = false; ready = true
            onStatus?("Gemini ready · account access checked when sending")
            return
        }
        if provider == .grok {
            let connection = GrokConnection()
            connection.onEvent = { [weak self] in self?.receive($0) }
            connection.onSession = { [weak self] in self?.thread = $0; self?.save() }
            grok = connection; grokExecutable = executable
            intentionalStop = false; ready = true
            onStatus?("Grok ready · account access checked when sending")
            return
        }
        if provider == .claude { try await connectClaude(executable); return }
        if provider == .local { try await connectLocal(); return }
        guard !connecting else { throw CodexConnection.error("\(provider.label) is already connecting. Please try again when it is ready.") }
        connecting = true; intentionalStop = false
        let generation = connectionGeneration
        defer { connecting = false }
        let runtime = CodexConnection(); client = runtime
        runtime.onEvent = { [weak self] event in self?.receive(event) }
        runtime.onDisconnect = { [weak self, weak runtime] in
            guard let self = self, self.client === runtime else { return }
            self.turnWasInterrupted = self.turnWasInterrupted || self.turn != nil
            self.ready = false; self.turn = nil; self.resolveAllRequests()
            self.settleRunningCommands(as: .unknown)
            guard !self.intentionalStop else { return }
            self.save()
            self.reconnectRequested = self.thread != nil
            self.onStatus?("Reconnecting…")
            self.resumeConnection()
        }
        do {
            if provider == .ergo {
                try await runtime.startErgo(executable: executable, directory: project,
                                           runtimeRoot: storageRoot == Self.base ? nil : storageRoot.appendingPathComponent("ErgoCodex", isDirectory: true))
            } else {
                try await runtime.start(executable: executable, project: project, persistentID: persistentRuntime ? id : nil)
            }
            // Resume also carries inference settings, so discover capabilities
            // before sending any thread or turn settings.
            let models: [[String: Any]]
            if provider == .ergo {
                // Bedrock has no OpenAI-compatible model-list endpoint. These
                // are documented profiles; account access is checked by inference.
                models = ModelCatalog.ergoRecords
            } else {
                do { models = try await runtime.listModels() }
                catch {
                    guard thread != nil else { throw error }
                    models = []
                }
            }
            codexModels = models
            onModels?(codexModels)
            if let thread = thread {
                var params = AccessMode.selected.threadParameters
                // Reattach to the existing thread without replacing its model,
                // reasoning or speed. Availability matters only for a new turn.
                params["threadId"] = thread
                params["cwd"] = project.path
                params["developerInstructions"] = AgentInstructions.text
                params["excludeTurns"] = true
                params["initialTurnsPage"] = ["limit": 1, "itemsView": "full", "sortDirection": "desc"]
                let revision = turnRevision
                let response = try await runtime.request("thread/resume", params)
                let reader = ProjectHistory(request: { method, params in try await runtime.request(method, params) })
                do { try await loadHistory(using: reader, refresh: true) }
                catch {
                    if needsHistory && history.isEmpty { throw error }
                    onStatus?("Using saved history")
                }
                if revision == turnRevision { restoreRuntimeState(response) }
            }
            guard generation == connectionGeneration, !intentionalStop else { throw CancellationError() }
            ready = true
            turnWasInterrupted = false
            save()
        } catch { client = nil; runtime.stop(); ready = false; throw error }
        onStatus?(turn == nil ? "Ready" : "Agent is working")
    }
    private func connectClaude(_ executable: URL, settings requestedSettings: InferenceSettings? = nil) async throws {
        guard !connecting else { throw CodexConnection.error("Claude Code is already connecting.") }
        connecting = true; intentionalStop = false
        defer { connecting = false }
        let settings = requestedSettings ?? inferenceSettings
        var models: [[String: Any]] = []
        if settings.tier == "fast" {
            models = try await ProviderModelDiscovery.models(for: .claude, executable: executable)
            onModels?(models)
            guard InferenceSettings.supportsClaudeFastMode(settings.model, in: models) else {
                throw CodexConnection.error("Fast mode isn’t advertised for \(settings.displayName). Choose Standard or another model, then retry.")
            }
        }
        do { try await loadClaudeHistory(refresh: true) }
        catch {
            if needsHistory && history.isEmpty { throw error }
            onStatus?("Using saved history; sync will retry when reopened.")
        }
        let runtime = ClaudeConnection()
        claude = runtime
        runtime.onEvent = { [weak self] in self?.receive($0) }
        runtime.onSession = { [weak self] id in self?.thread = id; self?.forkSource = nil; self?.save() }
        runtime.onModels = { [weak self] in self?.onModels?($0) }
        runtime.onDisconnect = { [weak self, weak runtime] in
            guard let self, self.claude === runtime else { return }
            self.ready = false; self.turn = nil; self.resolveAllRequests()
            self.settleRunningCommands(as: .unknown)
            if !self.intentionalStop {
                self.reconnectRequested = self.thread != nil
                self.onStatus?("Reconnecting…"); self.resumeConnection()
            }
        }
        do {
            try await runtime.start(executable: executable, project: project, settings: settings, resume: forkSource ?? thread, fork: forkSource != nil, models: models)
            claudeSettings = settings; ready = true; onStatus?("Claude Code connected")
        } catch { claude = nil; runtime.stop(); throw error }
    }
    /// A local model needs no executable, account or Internet: only a runtime
    /// serving the chosen model. An installed runtime is started if needed.
    func connectLocal() async throws {
        if ready { return }
        guard !connecting else { throw CodexConnection.error("The local model is already connecting.") }
        connecting = true; intentionalStop = false
        defer { connecting = false }
        onStatus?("Finding local models…")
        let model = try await resolveLocalModel(inferenceSettings.model)
        _ = localConnection()
        ready = true
        onStatus?(model.runtime.isLoopback ? "\(model.name) ready on this Mac" : "\(model.name) ready on \(model.runtime.name)")
    }
    /// Pins a chat with no model yet to the one it will actually use.
    private func resolveLocalModel(_ identifier: String) async throws -> LocalModel {
        let model = try await localModels.resolve(identifier)
        if storedInferenceSettings?.model != model.identifier {
            var settings = inferenceSettings
            settings.model = model.identifier; settings.tier = "default"
            setInferenceSettings(settings)
        }
        return model
    }
    private func localConnection() -> LocalModelConnection {
        if let local { return local }
        let connection = makeLocalConnection()
        connection.onEvent = { [weak self] in self?.receive($0) }
        local = connection
        return connection
    }
    private func sendLocal(_ prompt: String, attachments: [ChatAttachment], model: String?, queuedID: UUID?) async throws {
        _ = try Self.messageInput(prompt, attachments: attachments)
        guard turn == nil else { throw CodexConnection.error("The local model is still working. Stop it, or wait for it to finish.") }
        let chosen = try await resolveLocalModel(model ?? inferenceSettings.model)
        let connection = localConnection()
        // After a relaunch, a fork, or a move from a cloud chat the model has
        // no memory of this conversation. Messages still waiting are left out.
        if !connection.hasContext { connection.seed(from: history) }
        let images = try attachments.map { try Data(contentsOf: URL(fileURLWithPath: $0.path)) }
        if let queuedID { try markQueueSubmitting(queuedID, baseline: nil) }
        try connection.send(text: prompt, images: images, model: chosen, project: project, contextLength: localModels.contextLength)
        ready = true
        if title == "New chat" { title = String((prompt.isEmpty ? attachments.first?.name ?? "Image chat" : prompt).prefix(50)) }
        if queuedID == nil {
            if !prompt.isEmpty { report(.user, prompt) }
            for attachment in attachments { report(.user, Self.pretty(["type": "local_image", "path": attachment.path, "name": attachment.name])) }
        }
        save()
    }
    func connectOpenRouter() throws {
        guard OpenRouterConnection.sessionAPIKey != nil else {
            throw CodexConnection.error("Connect your OpenRouter API key in Settings → Accounts → OpenRouter first.")
        }
        if openrouter == nil {
            let connection = makeOpenRouterConnection()
            connection.onEvent = { [weak self] in self?.receive($0) }
            openrouter = connection
        }
        intentionalStop = false; ready = true; turnWasInterrupted = false
        onStatus?("OpenRouter ready")
    }

    private func sendOpenRouter(_ prompt: String, attachments: [ChatAttachment], model: String?, queuedID: UUID?) throws {
        _ = try Self.messageInput(prompt, attachments: attachments)
        guard turn == nil else { throw CodexConnection.error("Wait for OpenRouter to finish, or stop the current turn.") }
        try connectOpenRouter()
        guard let connection = openrouter else { return }
        let settings = InferenceSettings(model: model ?? inferenceSettings.model, effort: "default", tier: "default")
        guard !settings.model.isEmpty else { throw CodexConnection.error("Choose an OpenRouter model from the model menu first.") }
        if !connection.hasContext { connection.seed(from: history) }
        let images = try attachments.map { try Data(contentsOf: URL(fileURLWithPath: $0.path)) }
        if let queuedID { try markQueueSubmitting(queuedID, baseline: nil) }
        do {
            try connection.send(text: prompt, images: images, model: settings.model, project: project,
                                modelRecord: openRouterModelRecord(settings.model))
        } catch {
            if let queuedID { try? outbox.update(queuedID, state: .queued) }
            throw error
        }
        if queuedID == nil { setInferenceSettings(settings) }
        if title == "New chat" { title = String((prompt.isEmpty ? attachments.first?.name ?? "Image chat" : prompt).prefix(50)) }
        if queuedID == nil {
            if !prompt.isEmpty { report(.user, prompt) }
            for attachment in attachments { report(.user, Self.pretty(["type": "local_image", "path": attachment.path, "name": attachment.name])) }
        }
        save()
    }

    func isAuthenticated() async throws -> Bool {
        // A key is present, but only Bedrock inference can confirm its access.
        if provider == .ergo { return false }
        if provider == .openrouter { return OpenRouterConnection.sessionAPIKey != nil }
        // Gemini validates its own OAuth/API-key credentials when a turn starts.
        // CLI readiness is deliberately not reported as authenticated.
        if provider == .gemini || provider == .grok { return false }
        if provider == .local { return true }
        if provider == .claude { return try await ClaudeConnection.isAuthenticated() }
        guard let client = client, ready else { return false }
        return try await client.accountType() != nil
    }

    static func messageInput(_ prompt: String, attachments: [ChatAttachment]) throws -> [[String: Any]] {
        guard attachments.count <= ChatAttachment.maximumCount else { throw CodexConnection.error("Attach up to 8 images per message.") }
        var input: [[String: Any]] = prompt.isEmpty ? [] : [["type": "text", "text": prompt]]
        for attachment in attachments {
            guard FileManager.default.isReadableFile(atPath: attachment.path) else {
                throw CodexConnection.error("\(attachment.name) is unavailable. Remove it and attach it again.")
            }
            input.append(attachment.input)
        }
        guard !input.isEmpty else { throw CodexConnection.error("Add a message or an image first.") }
        return input
    }
    func send(_ prompt: String, attachments: [ChatAttachment] = [], model: String? = nil, effort: String? = nil, tier: String? = nil, queuedID: UUID? = nil) async throws {
        if provider == .openrouter {
            try sendOpenRouter(prompt, attachments: attachments, model: model, queuedID: queuedID)
            return
        }
        if provider == .gemini {
            try sendGemini(prompt, attachments: attachments, model: model, queuedID: queuedID)
            return
        }
        if provider == .grok {
            try await sendGrok(prompt, attachments: attachments, model: model, effort: effort, queuedID: queuedID)
            return
        }
        if provider == .claude {
            try await sendClaude(prompt, attachments: attachments, model: model, effort: effort, tier: tier, queuedID: queuedID)
            return
        }
        if provider == .local {
            try await sendLocal(prompt, attachments: attachments, model: model, queuedID: queuedID)
            return
        }
        guard let client = client, ready else { throw CodexConnection.error("Connect \(provider.label) first.") }
        await usageResetTask?.value
        try Task.checkCancellation()
        guard self.client === client, ready else { throw CodexConnection.error("Connect \(provider.label) first.") }
        if provider == .ergo, !attachments.isEmpty {
            throw CodexConnection.error("Amazon Ergo accepts text only. Remove the images or choose a model that supports them.")
        }
        let input = try Self.messageInput(prompt, attachments: attachments)
        let saved = inferenceSettings
        let requested = InferenceSettings(model: model ?? saved.model, effort: effort ?? saved.effort, tier: tier ?? saved.tier)
        // Steering supplies input to an existing turn and cannot change its tier.
        let settings: InferenceSettings
        if provider == .ergo {
            guard !requested.model.isEmpty,
                  requested.model.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
                  !requested.model.hasPrefix("amazon.ergo-") else {
                throw CodexConnection.error("Choose an Amazon Ergo inference profile, such as global.amazon.ergo-1.0. The base model ID cannot be invoked directly.")
            }
            guard InferenceSettings.ergoEfforts.contains(requested.effort) else {
                throw CodexConnection.error("Choose a supported Amazon Ergo reasoning effort. Ergo always uses reasoning.")
            }
            settings = InferenceSettings(model: requested.model, effort: requested.effort, tier: "default")
        } else if turn != nil { settings = requested }
        else { settings = try await confirmedCodexSettings(requested, using: client, refresh: true) }
        if queuedID == nil || settings != requested {
            setInferenceSettings(settings)
            if settings != requested { onModels?(codexModels) }
        }
        if thread == nil {
            let projectID = try await CodexProjects.resolve(project, using: client)
            var params = AccessMode.selected.threadParameters
            params.merge(settings.threadParameters) { _, value in value }
            params["cwd"] = project.path
            params["projectId"] = projectID
            params["developerInstructions"] = AgentInstructions.text
            serviceTierWarning = nil
            let result = try await client.request("thread/start", params)
            thread = (result["thread"] as? [String: Any])?["id"] as? String
            title = prompt.isEmpty ? attachments.first?.name ?? "Image chat" : String(prompt.prefix(50)); save()
            if let warning = serviceTierWarning { throw CodexConnection.error(warning) }
        }
        guard let thread = thread else { throw CodexConnection.error("No thread ID was returned.") }
        if queuedID == nil {
            if !prompt.isEmpty { report(.user, prompt) }
            for attachment in attachments {
                report(.user, Self.pretty(["type": "local_image", "path": attachment.path, "name": attachment.name]))
            }
        }
        var params: [String: Any] = ["threadId": thread, "input": input]
        if let queuedID {
            let baseline = try? await queuedRemoteItems()
            try markQueueSubmitting(queuedID, baseline: baseline?.compactMap { $0["id"] as? String })
        }
        if let turn = turn { params["expectedTurnId"] = turn; _ = try await client.request("turn/steer", params) }
        else {
            params.merge(AccessMode.selected.turnParameters(project: project)) { _, value in value }
            params["summary"] = "auto"
            params.merge(settings.turnParameters) { _, value in value }
            let revision = turnRevision
            let result: [String: Any]
            do { result = try await client.request("turn/start", params) }
            catch {
                checkUsageReset(after: ["message": error.localizedDescription])
                throw error
            }
            // A completion notification can arrive before the request reply.
            // Never resurrect that finished turn from its delayed acknowledgement.
            if revision == turnRevision { turn = (result["turn"] as? [String: Any])?["id"] as? String }
        }
    }
    private func sendClaude(_ prompt: String, attachments: [ChatAttachment], model: String?, effort: String?, tier: String?, queuedID: UUID? = nil) async throws {
        _ = try Self.messageInput(prompt, attachments: attachments)
        let saved = inferenceSettings
        let settings = InferenceSettings(model: model ?? saved.model, effort: effort ?? saved.effort, tier: tier ?? saved.tier)
        // Model, effort and speed changes are applied by restarting the idle CLI and resuming
        // the exact session ID, never by substituting another provider's model.
        if claudeSettings != settings {
            guard turn == nil else { throw CodexConnection.error("Wait for Claude to finish before changing its model, effort or speed.") }
            claude?.stop(); claude = nil; ready = false
            try await connectClaude(ClaudeConnection.executable(), settings: settings)
        }
        guard ready, let claude else { throw CodexConnection.error("Connect Claude Code first.") }
        var content: [[String: Any]] = prompt.isEmpty ? [] : [["type": "text", "text": prompt]]
        for attachment in attachments {
            let data = try Data(contentsOf: URL(fileURLWithPath: attachment.path))
            content.append(["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": data.base64EncodedString()]])
        }
        if let queuedID { try markQueueSubmitting(queuedID, baseline: nil) }
        try claude.send(content)
        if queuedID == nil { setInferenceSettings(settings) }
        if title == "New chat" { title = String((prompt.isEmpty ? attachments.first?.name ?? "Image chat" : prompt).prefix(50)) }
        if queuedID == nil {
            if !prompt.isEmpty { report(.user, prompt) }
            for attachment in attachments { report(.user, Self.pretty(["type": "local_image", "path": attachment.path, "name": attachment.name])) }
        }
        save()
    }
    private func sendGemini(_ prompt: String, attachments: [ChatAttachment], model: String?, queuedID: UUID?) throws {
        guard ready, let gemini, let executable = geminiExecutable else { throw CodexConnection.error("Connect Gemini CLI first.") }
        guard turn == nil else { throw CodexConnection.error("Wait for Gemini to finish, or stop the current turn.") }
        let settings = InferenceSettings(model: model ?? inferenceSettings.model, effort: "default", tier: "default")
        do {
            try gemini.send(prompt, attachments: attachments, executable: executable, project: project,
                            model: settings.model, resume: thread) {
                if let queuedID { try self.markQueueSubmitting(queuedID, baseline: nil) }
            }
        } catch {
            // send only throws before a child launches, so no prompt was sent.
            if let queuedID { try? outbox.update(queuedID, state: .queued) }
            throw error
        }
        if queuedID == nil { setInferenceSettings(settings) }
        if title == "New chat" { title = String((prompt.isEmpty ? attachments.first?.name ?? "Image chat" : prompt).prefix(50)) }
        if queuedID == nil {
            if !prompt.isEmpty { report(.user, prompt) }
            for attachment in attachments { report(.user, Self.pretty(["type": "local_image", "path": attachment.path, "name": attachment.name])) }
        }
        save()
    }
    private func sendGrok(_ prompt: String, attachments: [ChatAttachment], model: String?, effort: String?, queuedID: UUID?) async throws {
        guard ready, let grok, let executable = grokExecutable else { throw CodexConnection.error("Connect the Grok CLI first.") }
        guard turn == nil else { throw CodexConnection.error("Wait for Grok to finish, or stop the current turn.") }
        let settings = InferenceSettings(model: model ?? inferenceSettings.model, effort: effort ?? inferenceSettings.effort, tier: "default")
        do {
            try await grok.send(prompt, attachments: attachments, executable: executable, project: project,
                          model: settings.model, effort: settings.effort, resume: thread) {
                if let queuedID { try self.markQueueSubmitting(queuedID, baseline: nil) }
            }
        } catch {
            if let queuedID { try? outbox.update(queuedID, state: .queued) }
            throw error
        }
        if queuedID == nil { setInferenceSettings(settings) }
        if title == "New chat" { title = String((prompt.isEmpty ? attachments.first?.name ?? "Image chat" : prompt).prefix(50)) }
        if queuedID == nil {
            if !prompt.isEmpty { report(.user, prompt) }
            for attachment in attachments { report(.user, Self.pretty(["type": "local_image", "path": attachment.path, "name": attachment.name])) }
        }
        save()
    }

    func interrupt() async throws {
        if provider == .openrouter {
            guard let openrouter, turn != nil else { throw CodexConnection.error("No active turn.") }
            openrouter.interrupt(); return
        }
        if provider == .grok {
            guard let grok, turn != nil else { throw CodexConnection.error("No active turn.") }
            grok.interrupt(); return
        }
        if provider == .gemini {
            guard let gemini, turn != nil else { throw CodexConnection.error("No active turn.") }
            gemini.interrupt(); return
        }
        if provider == .local {
            guard let local, turn != nil else { throw CodexConnection.error("No active turn.") }
            local.interrupt(); return
        }
        if provider == .claude {
            guard let claude, turn != nil else { throw CodexConnection.error("No active turn.") }
            try await claude.interrupt(); return
        }
        guard let client = client, let thread = thread, let turn = turn else { throw CodexConnection.error("No active turn.") }
        _ = try await client.request("turn/interrupt", ["threadId": thread, "turnId": turn]); report(.system, "Interruption requested. Waiting for the runtime to confirm.")
    }
    func respond(_ id: Any, _ result: [String: Any]) throws {
        guard requests.contains(String(describing: id)) else { throw CodexConnection.error("This request is no longer pending.") }
        if provider == .openrouter {
            guard let openrouter, ready else { throw CodexConnection.error("OpenRouter is disconnected.") }
            try openrouter.respond(String(describing: id), result: result); resolveRequest(id); return
        }
        if provider == .claude {
            guard let claude, ready else { throw CodexConnection.error("Claude Code is disconnected.") }
            try claude.respond(String(describing: id), result: result); resolveRequest(id); return
        }
        if provider == .local {
            guard let local else { throw CodexConnection.error("The local model is no longer running this turn.") }
            try local.respond(String(describing: id), result: result); resolveRequest(id); return
        }
        guard let client = client, ready else { throw CodexConnection.error("\(provider.label) is disconnected.") }
        try client.respond(id, result: result); resolveRequest(id); report(.system, "Response sent. The action is not yet confirmed complete.")
    }
    func isPending(_ id: Any) -> Bool { requests.contains(String(describing: id)) }
    private func resolveRequest(_ id: Any) {
        let key = String(describing: id)
        if requests.remove(key) != nil { onRequestResolved?(key) }
    }
    private func resolveAllRequests() {
        let pending = requests; requests.removeAll()
        pending.forEach { onRequestResolved?($0) }
    }
    func fork() async throws -> Session {
        if provider == .gemini {
            throw CodexConnection.error("Gemini CLI does not support forking here yet. Start a new Gemini chat instead.")
        }
        if provider == .grok {
            throw CodexConnection.error("Grok does not support forking here yet. Start a new Grok chat instead.")
        }
        if provider == .local || provider == .openrouter {
            guard turn == nil else { throw CodexConnection.error("Finish or stop the model's turn before forking.") }
            // The fork rebuilds its context from this copied history on first send.
            let session = Session(project: project, title: title + " · fork", storageRoot: storageRoot, provider: provider)
            session.setInferenceSettings(inferenceSettings)
            session.reconcileHistory(history)
            return session
        }
        if provider == .claude {
            guard let thread, turn == nil else { throw CodexConnection.error("Finish the active Claude turn before forking.") }
            let session = Session(project: project, title: title + " · fork", storageRoot: storageRoot, provider: .claude, forkSource: thread)
            session.setInferenceSettings(inferenceSettings)
            session.reconcileHistory(history)
            return session
        }
        guard let client = client, let thread = thread, turn == nil else { throw CodexConnection.error("Finish or interrupt an active turn before forking.") }
        let result = try await client.request("thread/fork", ["threadId": thread])
        guard let newID = (result["thread"] as? [String: Any])?["id"] as? String else { throw CodexConnection.error("The runtime did not return a fork.") }
        let session = Session(project: project, title: title + " · fork", thread: newID, storageRoot: storageRoot, provider: provider)
        session.setInferenceSettings(inferenceSettings)
        session.reconcileHistory(history)
        session.report(.system, "Forked from \(thread). The runtime copied context; the original local feed remains intact."); return session
    }
    func export(_ url: URL) throws {
        flushProtocol(); persistence.sync {}
        try Data(contentsOf: folder.appendingPathComponent("protocol.jsonl")).write(to: url, options: .atomic)
    }
    /// Restore the connection, never manufacture a user message or a new turn.
    @discardableResult
    func reconnectAfterRestart() -> Bool {
        guard turnWasInterrupted else { return false }
        guard thread != nil || forkSource != nil else { turnWasInterrupted = false; return false }
        reconnectRequested = true
        resumeConnection()
        return true
    }

    func restoreRuntimeState(_ response: [String: Any]) {
        let metadata = response["thread"] as? [String: Any] ?? [:]
        let turns = (response["initialTurnsPage"] as? [String: Any])?["data"] as? [[String: Any]]
            ?? metadata["turns"] as? [[String: Any]] ?? []
        let isActive = (metadata["status"] as? [String: Any])?["type"] as? String == "active"
        turn = isActive ? turns.first(where: { $0["status"] as? String == "inProgress" })?["id"] as? String : nil
        streamed.removeAll()
        // Deltas after reconnection append to the hydrated prefix exactly once.
        if turn != nil {
            for record in history {
                if let id = record.itemID, let kind = StreamKind(rawValue: record.kind), [.prose, .image, .reasoning, .output].contains(kind) {
                    streamed[id, default: ""] += record.text
                }
            }
        }
    }

    func stop() {
        intentionalStop = true; connectionGeneration = UUID()
        usageResetTask?.cancel()
        turnWasInterrupted = turnWasInterrupted || turn != nil
        stopMessageQueue(); historyLoad?.cancel(); protocolRecovery?.cancel(); if isHistoryLoaded { save() }; flushProtocol(); persistence.sync {}
        client?.stop(terminateRuntime: !turnWasInterrupted)
        claude?.stop(); gemini?.stop(); grok?.stop(); local?.stop(); openrouter?.stop(); openrouter = nil; ready = false; turn = nil
    }
    func disconnectForAccessChange(to mode: AccessMode) {
        connectionGeneration = UUID(); turnWasInterrupted = false
        usageResetTask?.cancel()
        reconnectRequested = false; reconnectTask?.cancel(); reconnectTask = nil
        let runtime = client; client = nil; ready = false; turn = nil
        runtime?.stop(terminateRuntime: true); claude?.stop(); claude = nil; local?.stop(); resolveAllRequests()
        gemini?.stop(); gemini = nil
        grok?.stop(); grok = nil
        openrouter?.stop(); openrouter = nil
        settleRunningCommands(as: .interrupted)
        report(.system, "Access changed to \(mode.label). The \(provider.label) runtime was stopped. Existing file changes and independent background processes are not undone.")
        onStatus?(mode.label + " · disconnected")
    }

    func receive(_ original: [String: Any]) {
        lastRuntimeActivity = Date()
        let event = Self.redact(original) as? [String: Any] ?? [:]
        if let data = try? JSONSerialization.data(withJSONObject: event, options: .sortedKeys) {
            pendingProtocol.append(data); pendingProtocol.append(10)
            if pendingProtocol.count >= 256 * 1024 { flushProtocol() }
            if !pendingProtocol.isEmpty && !protocolFlushScheduled {
                protocolFlushScheduled = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.flushProtocol() }
            }
        }
        guard event["_direction"] as? String != "outgoing" else { return }
        let method = event["method"] as? String ?? "", p = event["params"] as? [String: Any] ?? [:]
        // The runtime also streams child agents. Their lifecycle must never
        // replace or finish this chat's turn, which queued input steers.
        if ["turn/started", "turn/completed"].contains(method),
           let eventThread = p["threadId"] as? String, let thread, eventThread != thread { return }
        if let id = event["id"], !method.isEmpty { requests.insert(String(describing: id)); onStatus?("Input required"); onRequest?(id, method, p); return }
        switch method {
        case "item/reasoning/summaryTextDelta": delta(.reasoning, p)
        case "item/agentMessage/delta": delta(.prose, p)
        case "item/commandExecution/outputDelta": delta(.output, p)
        case "item/started":
            if let item = p["item"] as? [String: Any] {
                if item["type"] as? String == "commandExecution" { report(.command, (item["cwd"] as? String ?? "") + "\n$ " + (item["command"] as? String ?? "Command unavailable"), language: "bash", item: item["id"] as? String, command: CommandActivity(state: .running, startedAt: Date())); onStatus?("Running command") }
                else if ["mcpToolCall", "dynamicToolCall", "webSearch"].contains(item["type"] as? String ?? "") { report(.tool, Self.pretty(item)) }
            }
        case "item/completed":
            guard let item = p["item"] as? [String: Any] else { return }
            let id = item["id"] as? String ?? "", type = item["type"] as? String ?? ""
            if type == "agentMessage", let text = item["text"] as? String {
                finish(.prose, text: text, item: id)
                if item["phase"] as? String == "final_answer" || item["phase"] == nil {
                    finalResponse = StreamRecord(kind: StreamKind.prose.rawValue, text: text, itemID: id, isFinalResponse: true)
                }
            }
            if type == "reasoning", let summary = item["summary"] as? [String] { finish(.reasoning, text: summary.joined(separator: "\n\n"), item: id) }
            if type == "commandExecution" {
                if let output = item["aggregatedOutput"] as? String { finish(.output, text: output, item: id) }
                finishCommand(item, id: id)
                report(.system, "Command status: \(item["status"] ?? "unknown") · exit \(item["exitCode"] ?? "unavailable") · duration \(item["durationMs"] ?? "unavailable") ms")
            }
            if type == "fileChange" { for change in item["changes"] as? [[String: Any]] ?? [] { report(.change, (change["path"] as? String ?? "") + "\n" + (change["diff"] as? String ?? Self.pretty(change)), language: "diff") } }
            if type == "contextCompaction" { report(.compaction, "The runtime reported context compaction. The condensed context and omitted material were not supplied in this event.") }
            if type == "imageGeneration" { reportGeneratedImage(item) }
            if ["mcpToolCall", "dynamicToolCall", "webSearch", "imageView"].contains(type) { report(.tool, Self.pretty(item)) }
        case "turn/diff/updated": report(.change, p["diff"] as? String ?? Self.pretty(p), language: "diff")
        case "turn/started":
            turnRevision += 1; turnWasInterrupted = false
            turnHadActivity = false; reportedTurnError = nil
            finalResponse = nil; streamed.removeAll(); turn = (p["turn"] as? [String: Any])?["id"] as? String; onStatus?("Agent is working")
            // Record the running turn now, so a quit or crash can resume it.
            save()
        case "turn/completed":
            turnRevision += 1; turnWasInterrupted = false
            let turnData = p["turn"] as? [String: Any] ?? [:]
            let status = turnData["status"] as? String ?? "unknown"
            if status == "completed", let items = turnData["items"] as? [[String: Any]] {
                for item in items where item["type"] as? String == "imageGeneration" { reportGeneratedImage(item) }
            }
            turn = nil; resolveAllRequests(); streamed.removeAll()
            settleRunningCommands(as: .unknown)
            let errorText = (turnData["error"] as? [String: Any]).map { $0["message"] as? String ?? Self.pretty($0) }
            // A turn the connection killed before any reply is pushed again.
            let retried = retryDroppedTurn(status: status, error: errorText)
            onStatus?(status == "completed" ? "Ready" : retried != nil ? "Connection dropped · resending" : "Turn \(status)")
            // Say why once; later attempts only update the queued bubble.
            if let errorText, retried != false, errorText != reportedTurnError { report(.error, errorText) }
            reportedTurnError = nil
            if retried == true { report(.system, "The connection dropped before a reply. ThoughtStream will keep resending this message until it goes through.") }
            if status == "completed" {
                if let items = turnData["items"] as? [[String: Any]],
                   let final = items.last(where: { $0["type"] as? String == "agentMessage" && $0["phase"] as? String == "final_answer" }),
                   let text = final["text"] as? String {
                    finalResponse = StreamRecord(kind: StreamKind.prose.rawValue, text: text, itemID: final["id"] as? String, isFinalResponse: true)
                }
                if let finalResponse, !finalResponse.text.isEmpty {
                    persistMutation(.init(final: finalResponse))
                    feed.finalizeResponse(finalResponse)
                    panes.forEach { $0.value?.finalizeResponse(finalResponse) }
                }
            } else if retried == nil { report(.system, "Turn \(status).") }
            finalResponse = nil; save(); flushProtocol()
            if status == "failed", let error = turnData["error"] as? [String: Any] {
                checkUsageReset(after: error)
            }
            // A resend is paced by its own timer rather than fired at once.
            if retried == nil { resumeMessageQueue() }
        case "account/login/completed": report(.system, Self.pretty(p)); onStatus?((p["success"] as? Bool) == true ? "Codex connected" : "Sign-in failed")
        case "serverRequest/resolved": if let id = p["requestId"] { resolveRequest(id) }
        case "runtime/stderr": report(.system, p["text"] as? String ?? "")
        case "warning":
            let message = p["message"] as? String ?? Self.pretty(p)
            if message.hasPrefix("Configured service tier "), message.contains("will be omitted from requests") {
                serviceTierWarning = "Codex could not apply your requested speed. Retry after availability refreshes, or choose another speed.\n\n" + message
                report(.error, serviceTierWarning!)
            } else { report(.system, message) }
        case "error":
            // A used-up allowance is said once and in words, so the conversation
            // can show it. Other runtime errors keep their full detail.
            if let message = (p["error"] as? [String: Any])?["message"] as? String, UsageLimitNotice.matches(message) {
                if message != reportedTurnError { report(.error, message) }
                reportedTurnError = message
            } else { report(.error, Self.pretty(p)) }
        case "account/updated": onStatus?(p["authMode"] as? String == "chatgpt" ? "ChatGPT connected" : "Sign in to ChatGPT")
        case "remoteControl/status/changed", "thread/tokenUsage/updated", "account/rateLimits/updated", "thread/status/changed", "thread/started", "model/rerouted", "item/reasoning/summaryPartAdded": break
        default:
            // Legacy compatibility events duplicate the typed app-server stream.
            if !method.isEmpty && !method.hasPrefix("codex/event/") { report(.system, method + "\n" + Self.pretty(p)) }
        }
    }
    /// Bring the saved history up to date with outcomes the protocol log holds
    /// but the journal missed: a final answer whose turn never completed, or a
    /// command recorded by an older build. Returns true when the log was read.
    private func recoverProtocolOutcomes() -> Bool {
        let url = folder.appendingPathComponent("protocol.jsonl")
        let size = persistence.sync { UInt64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
        protocolLength = size
        // A shorter log than the mark is a different log: read it from the start.
        let start = protocolRecoveredThrough <= size ? protocolRecoveredThrough : 0
        guard size > start else { protocolOutcomesCurrent = true; return false }
        guard size - start > Self.inlineProtocolRecoveryLimit else {
            let completed = persistence.sync { Self.completedItemEvents(at: url, from: start, to: size) }
            restoreFinalResponses(completed)
            restoreCommandOutcomes(completed)
            protocolOutcomesCurrent = true
            return true
        }
        // A long log takes seconds to read. The chat opens as it was saved and
        // is corrected when the read finishes, without holding up the window.
        protocolRecovery = Task.detached(priority: .utility) { [weak self] in
            let completed = Self.completedItemEvents(at: url, from: start, to: size)
            guard !Task.isCancelled else { return }
            await self?.finishProtocolRecovery(completed)
        }
        return false
    }
    private func finishProtocolRecovery(_ completed: [[String: Any]]) {
        protocolRecovery = nil
        // A chat released in the meantime reads its log again when next opened.
        guard isHistoryLoaded else { restoredLocalHistory = false; return }
        let before = residentFeed.records
        restoreFinalResponses(completed)
        restoreCommandOutcomes(completed)
        protocolOutcomesCurrent = true
        if residentFeed.records != before {
            let decorated = history
            panes.forEach { $0.value?.replace(decorated) }
        }
        save()
    }
    /// Completed answers and commands logged in a byte range, read in bounded
    /// pieces: a protocol log can run to gigabytes.
    private nonisolated static func completedItemEvents(at url: URL, from start: UInt64 = 0, to end: UInt64? = nil) -> [[String: Any]] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        if start > 0, (try? handle.seek(toOffset: start)) == nil { return [] }
        let marker = Data("item/completed".utf8)
        let escapedMarker = Data("item\\/completed".utf8)
        let answer = Data("\"agentMessage\"".utf8), command = Data("\"commandExecution\"".utf8)
        var events: [[String: Any]] = []
        func consider(_ line: Data) {
            guard line.range(of: marker) != nil || line.range(of: escapedMarker) != nil,
                  line.range(of: answer) != nil || line.range(of: command) != nil else { return }
            autoreleasepool {
                guard let event = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                      let params = event["params"] as? [String: Any], let item = params["item"] as? [String: Any],
                      let type = item["type"] as? String, ["agentMessage", "commandExecution"].contains(type) else { return }
                // Recovery needs final prose and command status, never tool
                // images, aggregated output, or the full protocol envelope.
                let keys = type == "agentMessage" ? ["id", "type", "phase", "text"] :
                    ["id", "type", "command", "cwd", "exitCode", "durationMs", "status"]
                let summary = item.filter { keys.contains($0.key) }
                events.append(["method": "item/completed", "params": ["item": summary]])
            }
        }
        var remaining = end.map { $0 > start ? $0 - start : 0 }
        var partial = Data()
        while remaining != 0, !Task.isCancelled {
            let wanted = Int(min(remaining ?? UInt64(4 << 20), UInt64(4 << 20)))
            guard let chunk = autoreleasepool(invoking: { try? handle.read(upToCount: wanted) }), !chunk.isEmpty else { break }
            if let left = remaining { remaining = left - UInt64(chunk.count) }
            var lineStart = chunk.startIndex
            while let newline = chunk[lineStart...].firstIndex(of: 10) {
                if partial.isEmpty { consider(chunk.subdata(in: lineStart..<newline)) }
                else { partial.append(chunk[lineStart..<newline]); consider(partial); partial = Data() }
                lineStart = chunk.index(after: newline)
            }
            if lineStart < chunk.endIndex { partial.append(chunk[lineStart...]) }
        }
        if !partial.isEmpty { consider(partial) }
        return events
    }
    /// The full protocol log, read from disk on demand rather than kept for every chat.
    func protocolSnapshot() -> [[String: Any]] {
        flushProtocol()
        let url = folder.appendingPathComponent("protocol.jsonl")
        guard let data = persistence.sync(execute: { try? Data(contentsOf: url) }) else { return [] }
        return data.split(separator: 10).compactMap { (try? JSONSerialization.jsonObject(with: Data($0))) as? [String: Any] }
    }
    private func restoreFinalResponses(_ events: [[String: Any]]) {
        var finals: [String: String] = [:]
        for event in events where event["method"] as? String == "item/completed" {
            guard let params = event["params"] as? [String: Any], let item = params["item"] as? [String: Any],
                  item["type"] as? String == "agentMessage", item["phase"] as? String == "final_answer",
                  let id = item["id"] as? String, let text = item["text"] as? String else { continue }
            finals[id] = text
        }
        guard !finals.isEmpty else { return }
        var restored = FeedBuffer()
        var seen = Set<String>()
        for var record in history {
            if record.kind == StreamKind.prose.rawValue, let id = record.itemID, let text = finals[id] {
                guard seen.insert(id).inserted else { continue }
                record.text = text; record.isFinalResponse = true
            }
            restored.append(record, merging: false)
        }
        feed = restored
    }

    private func finishCommand(_ item: [String: Any], id: String) {
        let previous = feed.records.last { $0.kind == StreamKind.command.rawValue && $0.itemID == id }
        let exit = item["exitCode"] as? Int
        let duration = item["durationMs"] as? Int
        let status = item["status"] as? String ?? ""
        let state = Self.commandState(status: status, exit: exit)
        let now = Date()
        let activity = CommandActivity(state: state, startedAt: previous?.command?.startedAt ?? previous?.time ?? now.addingTimeInterval(-Double(duration ?? 0) / 1000), finishedAt: now, durationMs: duration, exitCode: exit)
        if previous != nil { updateCommand(activity, id: id) }
        else if let text = item["command"] as? String {
            report(.command, (item["cwd"] as? String ?? "") + "\n$ " + text, language: "bash", item: id, command: activity)
        }
    }
    private func updateCommand(_ activity: CommandActivity, id: String) {
        guard feed.records.contains(where: { $0.kind == StreamKind.command.rawValue && $0.itemID == id }) else { return }
        persistMutation(.init(command: activity, itemID: id))
        feed.updateCommand(activity, itemID: id)
        panes.forEach { $0.value?.updateCommand(activity, itemID: id) }
        scheduleSave()
    }
    private static func commandState(status: String, exit: Int?) -> CommandActivity.State {
        if status == "interrupted" || status == "cancelled" { return .interrupted }
        if status == "failed" || status == "declined" || (exit != nil && exit != 0) { return .failed }
        if status == "succeeded" { return .succeeded }
        return exit == 0 ? .succeeded : .unknown
    }
    private func restoreCommandOutcomes(_ events: [[String: Any]]) {
        // Recover real completion results for commands recorded by older builds.
        var completed: [String: [String: Any]] = [:]
        for event in events where event["method"] as? String == "item/completed" {
            guard let params = event["params"] as? [String: Any], let item = params["item"] as? [String: Any], item["type"] as? String == "commandExecution", let id = item["id"] as? String else { continue }
            completed[id] = item
        }
        for record in history where record.kind == StreamKind.command.rawValue && record.command == nil {
            guard let id = record.itemID, let item = completed[id] else { continue }
            let duration = item["durationMs"] as? Int, exit = item["exitCode"] as? Int
            let activity = CommandActivity(state: Self.commandState(status: item["status"] as? String ?? "", exit: exit), startedAt: record.time, finishedAt: duration.map { record.time.addingTimeInterval(Double($0) / 1000) }, durationMs: duration, exitCode: exit)
            feed.updateCommand(activity, itemID: id)
        }
    }
    private func settleRunningCommands(as state: CommandActivity.State) {
        for record in feed.records where record.command?.state == .running {
            guard let id = record.itemID, var activity = record.command else { continue }
            activity.state = state; activity.finishedAt = Date()
            updateCommand(activity, id: id)
        }
    }
    /// A completed turn can repeat an earlier event, or supply the only copy
    /// after a disconnect. Image results are complete items, never text deltas.
    private func reportGeneratedImage(_ item: [String: Any]) {
        let id = item["id"] as? String
        let previous = id.flatMap { streamed[$0] }
        if let previous, !previous.isEmpty { return }
        if let image = NativeImageReference.generated(item) {
            report(.image, image.source, item: id)
            if let id { streamed[id] = image.source }
        } else if previous == nil {
            report(.tool, Self.pretty(item), item: id)
            if let id { streamed[id] = "" }
        }
    }

    private func finish(_ kind: StreamKind, text: String, item: String) {
        guard !text.isEmpty, streamed[item] != text else { return }
        let prior = streamed[item] ?? ""
        if !prior.isEmpty && text.hasPrefix(prior) {
            report(kind, String(text.dropFirst(prior.count)), item: item, delta: true)
        } else { report(kind, text, item: item) }
        streamed[item] = text
    }
    private func delta(_ kind: StreamKind, _ p: [String: Any]) {
        let id = p["itemId"] as? String ?? "", value = p["delta"] as? String ?? ""
        streamed[id, default: ""] += value; report(kind, value, item: id, delta: true)
    }
    nonisolated static func pretty(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value), let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]) else { return String(describing: value) }
        return String(decoding: data, as: UTF8.self)
    }
    nonisolated static func redact(_ value: Any, key: String = "") -> Any {
        if ["access_token", "refresh_token", "id_token", "authorization", "api_key", "apikey", "password", "accesstoken", "refreshtoken", "idtoken", "authurl"].contains(key.lowercased()) { return "[REDACTED]" }
        if let dict = value as? [String: Any] { return dict.reduce(into: [String: Any]()) { $0[$1.key] = redact($1.value, key: $1.key) } }
        if let array = value as? [Any] { return array.map { redact($0) } }
        // Every streamed token passes through here; only run the pattern when
        // one of its required literals is present.
        if let string = value as? String {
            guard string.contains("sk-") || string.contains("Bearer ") else { return string }
            return secretPattern.stringByReplacingMatches(in: string, range: NSRange(string.startIndex..., in: string), withTemplate: "[REDACTED]")
        }
        return value
    }
    nonisolated private static let secretPattern = try! NSRegularExpression(pattern: "\\bsk-(?:proj-)?[A-Za-z0-9_-]{16,}|Bearer [A-Za-z0-9._~-]+")
}
