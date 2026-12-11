import Foundation
import SwiftUI

struct Account: Codable, Identifiable {
    var id = UUID()
    var name: String
    var provider: Provider
    var model: String
}

enum Role: String, Codable { case user, assistant }

struct ModelLogEvent: Codable, Identifiable {
    var id = UUID()
    var time = Date()
    let message: String
}

struct Entry: Codable, Identifiable {
    var id = UUID()
    var role: Role
    var text: String
    var date = Date()
    var citations: [WebCitation]?
    var claudeContent: Data?
    var modelLog: [ModelLogEvent]?
}

struct ThoughtStream: Codable, Identifiable {
    var id = UUID()
    var title: String
    var accountID: UUID?
    var signature: String
    var entries: [Entry] = []
    var draft = ""
    var pending = false
    var interruptedReply: String?
    var error: String?
    var isClosed: Bool?
    var webResearch: Bool?

    var usesWebResearch: Bool { webResearch ?? true }

    var needsAccount: Bool { accountID == nil && entries.isEmpty }
}

struct Library: Codable {
    var accounts: [Account] = []
    var streams: [ThoughtStream] = []

    static var preview: Library {
        let examples = [
            ("Reading room", "OpenAI", "How should a reading list feel on a phone?",
             "Like a shelf you can carry. Put the book in front, keep the controls quiet, and return the reader to the exact passage they left.",
             "Start with one saved passage and a margin note. The collection can grow from there."),
            ("Field notes", "Anthropic", "I’m collecting sounds on a morning walk. What should I listen for?",
             "Stop at the same corner twice. The first time, listen for the loudest sound. The second time, listen for what fills the space behind it.",
             "Record the time and one detail you would otherwise forget."),
            ("Small experiments", "OpenAI", "What’s a small way to test a new idea?",
             "Give someone the simplest version that lets them make a real choice. Watch where they pause before you ask what they think.",
             "Write down one thing they understood immediately and one thing they had to ask."),
            ("Sketchbook", "Anthropic", "I have ten minutes to sketch. Where should I start?",
             "Pick one object on the table and draw the space around it. The gaps between a mug handle and its shadow give you a place to start.",
             "Turn the page and try the same object from a different angle.")
        ]
        // SceneStorage can restore a sample pane before an account has been connected.
        return Library(streams: examples.enumerated().map { index, example in
            let (title, provider, prompt, reply, closing) = example
            let id = UUID(uuid: (0x87, 0xd5, 0x19, 0xeb, 0x58, 0x61, 0x48, 0x57,
                                 0xb8, 0x1a, 0x76, 0x16, 0x62, 0xb8, 0x78, UInt8(index)))
            return ThoughtStream(id: id, title: title, signature: provider, entries: [
                Entry(role: .user, text: prompt),
                Entry(role: .assistant, text: reply + "\n\n" + closing)
            ])
        })
    }
}

@MainActor
final class Workspace: ObservableObject {
    @Published private(set) var library = Library()
    @Published private(set) var liveText: [UUID: String] = [:]
    @Published private(set) var unsavedReplies: [UUID: Entry] = [:]
    @Published private(set) var webActivity: [UUID: String] = [:]
    @Published var notice: String?
    private var tasks: [UUID: (attempt: UUID, task: Task<Void, Never>, connection: URLSessionDataTask?)] = [:]
    private let beginBackgroundExecution: @MainActor (@escaping @MainActor () -> Void) -> any ReplyBackgroundExecution
    private let file: URL
    private var canSave = true
    private let session: URLSession

    init(file: URL = URL.applicationSupportDirectory.appending(path: "ThoughtStream-v1.json"),
         session: URLSession = .shared,
         beginBackgroundExecution: @escaping @MainActor (@escaping @MainActor () -> Void) -> any ReplyBackgroundExecution = {
             SystemReplyBackgroundExecution(onExpiration: $0)
         }) {
        self.beginBackgroundExecution = beginBackgroundExecution
        self.file = file
        self.session = session
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-preview-fixture") {
            library = .preview
            if ProcessInfo.processInfo.arguments.contains("-reconnect-fixture") {
                let account = Account(name: "Replacement account", provider: .openAI, model: "fixture")
                library.accounts = [account]
                library.streams = [ThoughtStream(title: "Disconnected chat", accountID: UUID(), signature: "Old account",
                                                 entries: [Entry(role: .assistant, text: "An earlier reply")],
                                                 draft: "My unsent draft")]
            }
            if ProcessInfo.processInfo.arguments.contains("-markdown-fixture") {
                library.streams[0].entries = [
                    Entry(role: .user, text: "Show me a link"),
                    Entry(role: .assistant, text: "## Reading notes\n\nA **short** reading list.\n\n[Open example](https://example.org/)")
                ]
            }
            if ProcessInfo.processInfo.arguments.contains("-model-log-fixture") {
                library.streams[0].entries[0].modelLog = ["Request to OpenAI · fixture", "Searching the web…", "Reply completed"]
                    .map { ModelLogEvent(message: $0) }
            }
            if ProcessInfo.processInfo.arguments.contains("-overview-fixture") {
                library.streams.append(ThoughtStream(title: "Fifth chat", signature: "Sample",
                    entries: (1...24).map { Entry(role: .assistant, text: "Fifth chat reply \($0)") }))
            }
            return
        }
        #endif
        guard FileManager.default.fileExists(atPath: file.path) else {
            library = .preview
            return
        }
        do {
            library = try JSONDecoder().decode(Library.self, from: Data(contentsOf: file))
            for index in library.streams.indices where library.streams[index].pending && library.streams[index].error == nil {
                library.streams[index].error = "The previous reply was interrupted. Retry to continue."
            }
        } catch {
            canSave = false
            notice = "The saved workspace couldn’t be opened. Its file has been preserved."
        }
    }

    private func persist() throws {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-preview-fixture") { return }
        #endif
        guard canSave else { throw Problem("Workspace storage is unavailable.") }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        // A reply can finish while locked. Atomic replacement creates a protected file
        // from the in-memory library. The closed file still requires an unlock to read.
        try JSONEncoder().encode(library).write(to: file, options: [.atomic, .completeFileProtectionUnlessOpen])
    }

    private func update(_ change: (inout Library) -> Void) throws {
        let before = library
        change(&library)
        do { try persist() }
        catch { library = before; throw error }
    }

    func connect(name: String, provider: Provider, model: String, key: String, attachTo streamID: UUID? = nil) throws -> UUID {
        if let streamID { try requireReconnectable(streamID) }
        let account = Account(name: name, provider: provider, model: model)
        let stream = ThoughtStream(title: "New chat", accountID: account.id, signature: name)
        try Credentials.save(key, for: account.id)
        do {
            try update { library in
                library.accounts.append(account)
                if let streamID, let index = library.streams.firstIndex(where: { $0.id == streamID }) {
                    library.streams[index].accountID = account.id
                    library.streams[index].signature = account.name
                } else {
                    library.streams.append(stream)
                }
            }
        } catch {
            try? Credentials.remove(account.id)
            throw error
        }
        return streamID ?? stream.id
    }

    func disconnect(_ account: Account) throws {
        guard !library.streams.contains(where: { $0.accountID == account.id && tasks[$0.id] != nil }) else {
            throw Problem("Wait for this account’s active replies to finish.")
        }
        let before = library
        try update { $0.accounts.removeAll { $0.id == account.id } }
        do {
            try Credentials.remove(account.id)
        } catch {
            let removalError = error
            do { try update { $0 = before } }
            catch { notice = "The key could not be removed and the account could not be restored to storage." }
            throw removalError
        }
    }

    private func requireReconnectable(_ streamID: UUID) throws {
        guard library.streams.contains(where: { $0.id == streamID }) else { throw Problem("This chat is no longer available.") }
        guard tasks[streamID] == nil, unsavedReplies[streamID] == nil else {
            throw Problem("Finish and save this chat’s reply before changing its account.")
        }
    }

    func reconnect(_ streamID: UUID, to accountID: UUID) throws {
        try requireReconnectable(streamID)
        guard let account = library.accounts.first(where: { $0.id == accountID }) else {
            throw Problem("This account is no longer connected.")
        }
        try update { library in
            guard let index = library.streams.firstIndex(where: { $0.id == streamID }) else { return }
            library.streams[index].accountID = account.id
            library.streams[index].signature = account.name
        }
    }

    func newStream(for account: Account?, after id: UUID? = nil) throws -> UUID {
        let titles = Set(library.streams.map(\.title))
        var title = "New chat"
        var number = 1
        while titles.contains(title) {
            number += 1
            title = "New chat \(number)"
        }
        let stream = ThoughtStream(title: title, accountID: account?.id, signature: account?.name ?? "")
        try update { library in
            let position = id.flatMap { id in library.streams.firstIndex { $0.id == id } }.map { $0 + 1 }
            library.streams.insert(stream, at: position ?? library.streams.endIndex)
        }
        return stream.id
    }

    func setClosed(_ closed: Bool, id: UUID) throws {
        guard let index = library.streams.firstIndex(where: { $0.id == id }) else { return }
        try update { $0.streams[index].isClosed = closed }
    }

    func setWebResearch(_ enabled: Bool, id: UUID) {
        guard let index = library.streams.firstIndex(where: { $0.id == id }) else { return }
        do { try update { $0.streams[index].webResearch = enabled } }
        catch { notice = error.localizedDescription }
    }

    func setDraft(_ value: String, id: UUID) {
        guard let i = library.streams.firstIndex(where: { $0.id == id }) else { return }
        library.streams[i].draft = value
        do { try persist() } catch { notice = error.localizedDescription }
    }

    private func log(_ message: String, in id: UUID) {
        guard let stream = library.streams.firstIndex(where: { $0.id == id }),
              let turn = library.streams[stream].entries.indices.last,
              library.streams[stream].entries[turn].role == .user else { return }
        if library.streams[stream].entries[turn].modelLog == nil { library.streams[stream].entries[turn].modelLog = [] }
        library.streams[stream].entries[turn].modelLog?.append(ModelLogEvent(message: message))
    }

    func send(_ id: UUID) {
        guard tasks[id] == nil, unsavedReplies[id] == nil, let i = library.streams.firstIndex(where: { $0.id == id }),
              let account = library.accounts.first(where: { $0.id == library.streams[i].accountID }) else { return }
        do {
            let key = try Credentials.read(account.id)
            let text = library.streams[i].draft.trimmingCharacters(in: .whitespacesAndNewlines)
            guard library.streams[i].pending || !text.isEmpty else { return }
            try update { library in
                if !library.streams[i].pending {
                    if library.streams[i].entries.isEmpty { library.streams[i].title = String(text.prefix(54)) }
                    library.streams[i].entries.append(Entry(role: .user, text: text))
                    library.streams[i].draft = ""
                }
                library.streams[i].pending = true
                library.streams[i].error = nil
            }
            let history = library.streams[i].entries
            let browsing = library.streams[i].usesWebResearch
            log("Request to " + account.provider.rawValue + " · " + account.model, in: id)
            liveText[id] = ""
            let attempt = UUID()
            let task = Task { [self] in
                let execution = beginBackgroundExecution { [weak self] in
                    self?.expireReply(id, attempt: attempt)
                }
                var saved = false
                defer {
                    execution.finish(success: saved)
                    if tasks[id]?.attempt == attempt { clearActiveReply(id) }
                }
                do {
                    try Task.checkCancellation()
                    let result = try await account.provider.stream(
                        key: key, model: account.model, history: history, browsing: browsing, session: session,
                        onConnected: { connection in
                            guard self.tasks[id]?.attempt == attempt else {
                                connection.cancel()
                                return
                            }
                            self.tasks[id]?.connection = connection
                            execution.update(stage: .connected)
                        },
                        onActivity: { activity in
                            guard self.tasks[id]?.attempt == attempt else { return }
                            execution.update(stage: .researching)
                            if self.webActivity[id] != activity { self.log(activity, in: id) }
                            self.webActivity[id] = activity
                        },
                        onLog: { message in
                            if self.tasks[id]?.attempt == attempt { self.log(message, in: id) }
                        }
                    ) { delta in
                        guard self.tasks[id]?.attempt == attempt else { return }
                        execution.update(stage: .writing)
                        if self.webActivity[id] != nil { self.webActivity[id] = nil }
                        self.liveText[id, default: ""] += delta
                    }
                    guard tasks[id]?.attempt == attempt else { return }
                    log("Reply completed", in: id)
                    unsavedReplies[id] = Entry(role: .assistant, text: liveText[id] ?? "",
                                               citations: result.citations.isEmpty ? nil : result.citations,
                                               claudeContent: result.claudeContent)
                    saveReply(id)
                    saved = unsavedReplies[id] == nil
                } catch {
                    if tasks[id]?.attempt == attempt { recordInterruption(error.localizedDescription, id: id) }
                }
            }
            tasks[id] = (attempt, task, nil)
        } catch { notice = error.localizedDescription }
    }

    /// Retry storage without issuing another provider request.
    func saveReply(_ id: UUID) {
        guard let entry = unsavedReplies[id], let i = library.streams.firstIndex(where: { $0.id == id }) else { return }
        do {
            try update {
                $0.streams[i].entries.append(entry)
                $0.streams[i].pending = false
                $0.streams[i].interruptedReply = nil
                $0.streams[i].error = nil
            }
            unsavedReplies[id] = nil
        } catch {
            library.streams[i].error = "The reply is ready but couldn’t be saved. Choose Save reply to try again."
        }
    }

    private func expireReply(_ id: UUID, attempt: UUID) {
        guard let active = tasks[id], active.attempt == attempt else { return }
        active.task.cancel()
        active.connection?.cancel()
        recordInterruption("Background work ended before the reply finished. Retry to request it again.", id: id)
        clearActiveReply(id)
    }

    private func recordInterruption(_ message: String, id: UUID) {
        guard let i = library.streams.firstIndex(where: { $0.id == id }) else { return }
        log(message, in: id)
        if let partial = liveText[id], !partial.isEmpty { library.streams[i].interruptedReply = partial }
        library.streams[i].error = message
        do { try persist() } catch { notice = error.localizedDescription }
    }

    private func clearActiveReply(_ id: UUID) {
        tasks[id] = nil
        liveText[id] = nil
        webActivity[id] = nil
    }
}
