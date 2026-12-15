import AppKit
import XCTest
@testable import ThoughtStream

/// Opt-in timing probe. Exercises the workspace action handlers and their
/// synchronous AppKit layout with disposable sessions, without launching the app.
final class ChatInteractionPerformanceTests: XCTestCase {
    /// Long tool output stays collapsed when the user drags a divider. Use
    /// the real renderer, row and text views to include their layout costs.
    @MainActor
    func testResizeWithLongCollapsedOutput() throws {
        guard let raw = ProcessInfo.processInfo.environment["THOUGHTSTREAM_LOG_LINES"],
              let count = Int(raw), count > 12 else { throw XCTSkip("Set THOUGHTSTREAM_LOG_LINES=2000 to profile a long activity log") }
        let source = (0..<count).map { "Log entry \($0) with enough detail to wrap onto a new line in a narrow chat." }.joined(separator: "\n")
        var renderer = NativeFeedRenderer(size: 14, analyses: [:])
        let blocks = renderer.render(StreamRecord(kind: "Output", text: source))
        let row = NativeFeedRow(blocks: blocks, width: 460, images: [:], openHTML: { _ in }, openImage: { _ in })
        let height = row.contentHeight
        XCTAssertLessThan(height, 500)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = row
        defer { window.close() }
        row.layoutSubtreeIfNeeded()
        var times: [Double] = []
        for step in 1...24 {
            let width = CGFloat(460 + step * 3)
            let start = CACurrentMediaTime()
            let current = row.reflow(width: width, images: [:])
            window.setContentSize(NSSize(width: width, height: current))
            row.layoutSubtreeIfNeeded()
            times.append((CACurrentMediaTime() - start) * 1000)
            XCTAssertEqual(current, height)
        }
        times.sort()
        print(String(format: "CHAT_OUTPUT lines=%d resize_median_ms=%.3f resize_max_ms=%.3f",
                     count, times[times.count / 2], times.last!))
    }

    @MainActor
    func testResizeAfterVisitingEveryChat() throws {
        guard let raw = ProcessInfo.processInfo.environment["THOUGHTSTREAM_VISITED_CHATS"],
              let count = Int(raw), count >= 6 else { throw XCTSkip("Set THOUGHTSTREAM_VISITED_CHATS=24 to profile a warm workspace") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sessions = (0..<count).map { Session(project: directory, title: "Visited \($0)", storageRoot: directory) }
        for session in sessions {
            for index in 0..<12 {
                session.report(index.isMultiple(of: 3) ? .user : .prose,
                               "Message \(index). " + String(repeating: "The reader should keep their place. ", count: 18))
            }
        }
        let store = WorkspaceStateStore(url: directory.appendingPathComponent("workspace.json"))
        let workspace = WorkspaceWindow(restoredSessions: sessions, stateStore: store)
        let window = try XCTUnwrap(workspace.window)
        defer { workspace.stopAll(); window.close() }
        window.setContentSize(NSSize(width: 1680, height: 900))
        let content = try XCTUnwrap(window.contentView)
        func collect<T: NSViewController>(_ type: T.Type, in node: NSViewController) -> [T] {
            let here = (node as? T).map { [$0] } ?? []
            return here + node.children.flatMap { collect(type, in: $0) }
        }
        let root = try XCTUnwrap(window.contentViewController)
        let area = try XCTUnwrap(collect(PaneCanvasController.self, in: root).first)
        let panes = collect(ChatColumn.self, in: root)
        let hosts = try XCTUnwrap(area.layout).paneViews
        for i in panes.indices {
            workspace.select(i)
            XCTAssertTrue(panes[i].isMounted)
            XCTAssertEqual(panes[i].conversation.records.count, 12)
            XCTAssertEqual(panes[i].session?.id, sessions[i].id)
            panes[i].prompt.string = "My draft \(i)"
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        workspace.select(0)
        area.scroll(to: .zero)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        var times: [Double] = []
        for step in 1...16 {
            let start = CACurrentMediaTime()
            window.setContentSize(NSSize(width: 1680 + CGFloat(step) * 5, height: 900))
            content.layoutSubtreeIfNeeded()
            area.fit()
            times.append((CACurrentMediaTime() - start) * 1000)
        }
        times.sort()
        print(String(format: "CHAT_VISITED panes=%d mounted=%d resize_median_ms=%.3f resize_max_ms=%.3f",
                     count, panes.filter(\.isMounted).count, times[times.count / 2], times.last!))
        workspace.select(count - 1)
        XCTAssertTrue(panes.last?.isMounted == true)
        XCTAssertFalse(hosts.last!.visibleRect.isEmpty)
        XCTAssertEqual(panes.last?.conversation.records.count, 12)
        XCTAssertEqual(panes.last?.prompt.string, "My draft \(count - 1)")
    }

    @MainActor
    func testLongConversationOpen() throws {
        guard let raw = ProcessInfo.processInfo.environment["THOUGHTSTREAM_HISTORY_MESSAGES"],
              let count = Int(raw), count > 100 else { throw XCTSkip("Set THOUGHTSTREAM_HISTORY_MESSAGES=300 for long transcripts") }
        let body = String(repeating: "A sentence of ordinary length that wraps. ", count: 30)
        let messages = (0..<count).map {
            StreamRecord(kind: $0.isMultiple(of: 2) ? "You" : "Agent", text: "Message \($0). " + body)
        }
        var times: [Double] = []
        var rendered = 0
        for _ in 0..<5 {
            autoreleasepool {
                let panel = ConversationView(frame: NSRect(x: 0, y: 0, width: 520, height: 400))
                let window = NSWindow(contentRect: panel.frame, styleMask: .borderless, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = panel
                defer { window.close() }
                panel.layoutSubtreeIfNeeded()
                let start = CACurrentMediaTime()
                panel.replace(messages)
                panel.layoutSubtreeIfNeeded()
                times.append((CACurrentMediaTime() - start) * 1000)
                rendered = messages.count - panel.firstRendered
                XCTAssertEqual(panel.records, messages)
                XCTAssertTrue(panel.transcript.string.contains("Message \(count - 1). "))
                XCTAssertEqual(panel.scroll.documentVisibleRect.maxY, panel.transcript.bounds.maxY, accuracy: 1)
                XCTAssertGreaterThan(panel.transcript.bounds.height, panel.scroll.contentSize.height * 2)
            }
        }
        times.sort()
        print(String(format: "CHAT_HISTORY messages=%d rendered=%d open_median_ms=%.3f open_max_ms=%.3f",
                     count, rendered, times[times.count / 2], times.last!))
    }

    @MainActor
    func testChatInteractions() throws {
        let environment = ProcessInfo.processInfo.environment
        let counts = (environment["THOUGHTSTREAM_CHAT_BENCHMARK"] ?? "").split(separator: ",").compactMap { Int($0) }
        guard !counts.isEmpty else { throw XCTSkip("Set THOUGHTSTREAM_CHAT_BENCHMARK=4,12,32 to measure chat interactions") }
        if environment["THOUGHTSTREAM_CHAT_DISPLAY"] == "1" { print("CHAT_DISPLAY AppKit drawing and Core Animation flush enabled") }
        let previous = InterfaceStyle.current
        InterfaceStyle.current = .breathe
        defer { InterfaceStyle.current = previous }
        let rounds = max(1, Int(environment["THOUGHTSTREAM_CHAT_ROUNDS"] ?? "") ?? 5)
        for count in counts where count > 0 {
            try autoreleasepool {
                try benchmark(count: count, rounds: rounds)
            }
        }
    }

    @MainActor
    private func benchmark(count: Int, rounds: Int) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = WorkspaceStateStore(url: directory.appendingPathComponent("workspace.json"))
        let sessions = (0..<count).map { Session(project: directory, title: "Conversation \($0)", storageRoot: directory) }
        for session in sessions.prefix(5) {
            for index in 0..<20 {
                session.report(index.isMultiple(of: 3) ? .user : .prose,
                               "Message \(index). " + String(repeating: "Keep the chat readable while the pane width changes. ", count: 10))
            }
        }
        // Realistic sidebar size without reading any personal chats. The
        // unopened archive supplies metadata only, as on a normal launch.
        let countInArchive = max(0, Int(ProcessInfo.processInfo.environment["THOUGHTSTREAM_CHAT_ARCHIVE"] ?? "") ?? 0)
        let archive = (0..<countInArchive).map { index in
            let project = directory.appendingPathComponent("Project \(index % 60)")
            let metadata = Data("{\"lastActivity\":100,\"lastConversationActivity\":100}".utf8)
            return Session(project: project, title: "Saved \(index)", storageRoot: directory,
                           deferHistory: true, restoredMetadata: metadata)
        }
        let start = CACurrentMediaTime()
        let workspace = WorkspaceWindow(restoredSessions: sessions + archive, stateStore: store)
        let window = try XCTUnwrap(workspace.window)
        defer { workspace.stopAll(); window.close() }
        let content = try XCTUnwrap(window.contentView)
        let root = try XCTUnwrap(window.contentViewController)
        window.setContentSize(NSSize(width: 1700, height: 900))
        let includeDisplay = ProcessInfo.processInfo.environment["THOUGHTSTREAM_CHAT_DISPLAY"] == "1"
        // Let AppKit render into a visible window for the optional drawing run.
        // Keep the regular synchronous layout probe transparent.
        if !includeDisplay { window.alphaValue = 0 }
        window.orderBack(nil)
        func finishLayout() {
            content.layoutSubtreeIfNeeded()
            if includeDisplay {
                window.displayIfNeeded()
                CATransaction.flush()
            }
        }
        finishLayout()
        let openMS = (CACurrentMediaTime() - start) * 1000
        func collect<T: NSViewController>(_ type: T.Type, in node: NSViewController) -> [T] {
            let here = (node as? T).map { [$0] } ?? []
            return here + node.children.flatMap { collect(type, in: $0) }
        }
        func columns() -> [ChatColumn] { collect(ChatColumn.self, in: root) }
        let canvas = try XCTUnwrap(collect(PaneCanvasController.self, in: root).first)
        let original = columns()
        XCTAssertEqual(original.count, count)
        XCTAssertTrue(window.isVisible)
        print(String(format: "CHAT_PERF panes=%d open_ms=%.3f mounted=%d", count, openMS, original.filter(\.isMounted).count))
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        var samples = [String: [Double]]()
        func time(_ action: String, _ operation: () -> Void) {
            let start = CACurrentMediaTime()
            operation()
            finishLayout()
            samples[action, default: []].append((CACurrentMediaTime() - start) * 1000)
            if includeDisplay {
                // Outside the timer, let events and animations run between inputs.
                RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 60))
            }
        }
        let source = original[0]
        let payload = ChatTabDrag(sessionID: sessions[0].id, columnID: source.columnID)
        source.prompt.string = "Unsaved draft"
        if count > 1, ProcessInfo.processInfo.environment["THOUGHTSTREAM_CHAT_AUTOMATIC"] != "1" {
            let target = original[1]
            let targetHost = try XCTUnwrap(target.view.superview as? TabSplitHostView)
            let point = targetHost.convert(NSPoint(x: 8, y: targetHost.bounds.midY), to: nil)
            for _ in 0..<50 {
                time("hover") {
                    let match = TabSplitHostView.previewDestination(for: payload, at: point, in: content)
                    XCTAssertTrue(match?.0 === targetHost)
                }
            }
            TabSplitHostView.clearPreviews(in: content)
            for _ in 0..<rounds {
                time("focus") { workspace.focusNextPane(nil) }
                time("focus") { workspace.focusPreviousPane(nil) }
            }
            let split = try XCTUnwrap(source.view.superview?.superview as? NSSplitView)
            let width = try XCTUnwrap(source.view.superview).frame.width
            for step in 1...24 {
                time("resize") { split.setPosition(width + CGFloat(step * 2), ofDividerAt: 0) }
            }
        }
        for _ in 0..<rounds {
            if count > 1 {
                let target = original[1]
                time("move") { XCTAssertTrue(workspace.dropTab(payload, on: .right, in: target)) }
                time("move") { XCTAssertTrue(workspace.dropTab(payload, on: .left, in: target)) }
                XCTAssertTrue(columns().first === source)
            }
            time("add") { workspace.newChat(nil) }
            let added = try XCTUnwrap(columns().first { !original.contains($0) })
            XCTAssertTrue(window.firstResponder === added.prompt)
            time("close") { workspace.closePane(added) }
            canvas.cancelCloseTransition()
            XCTAssertEqual(columns().map(\.columnID), original.map(\.columnID))
            XCTAssertEqual(source.prompt.string, "Unsaved draft")
            workspace.select(0)
            RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        }
        if count == 4 {
            // Also exercise selection and dismissal of a real conversation.
            // Close and reopen beside the first chat so each round starts
            // with the same order, history and drafts.
            for _ in 0..<rounds {
                time("select") { workspace.select(1, centerPane: true) }
                let second = try XCTUnwrap(columns().first { $0.session === sessions[1] })
                XCTAssertTrue(window.firstResponder === second.prompt)
                second.prompt.string = "Another draft"
                time("select") { workspace.select(0, centerPane: true) }
                time("closeFilled") { workspace.closePane(second) }
                canvas.cancelCloseTransition()
                XCTAssertTrue(window.firstResponder === source.prompt)
                time("reopen") { workspace.reopenClosedTab(nil) }
                let restored = try XCTUnwrap(columns().first { $0.session === sessions[1] })
                XCTAssertEqual(restored.conversation.records.count, 20)
                XCTAssertEqual(restored.prompt.string, "Another draft")
                XCTAssertEqual(source.prompt.string, "Unsaved draft")
                XCTAssertTrue(window.firstResponder === restored.prompt)
                XCTAssertEqual(columns().compactMap { $0.session?.id }, sessions.map(\.id))
                workspace.select(0)
                RunLoop.main.run(until: Date().addingTimeInterval(0.04))
            }
        }
        XCTAssertFalse(archive.contains(where: \.isHistoryLoaded))
        for (action, values) in samples.sorted(by: { $0.key < $1.key }) {
            let sorted = values.sorted()
            let median = sorted[sorted.count / 2]
            let p95 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
            print(String(format: "CHAT_PERF panes=%d action=%@ n=%d median_ms=%.3f p95_ms=%.3f",
                         count, action, sorted.count, median, p95))
        }
    }
}
