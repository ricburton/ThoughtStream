import AppKit
import XCTest
@testable import ThoughtStream

final class ConversationImageTests: XCTestCase {
    @MainActor
    private func png(width: Int, height: Int) throws -> Data {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        let rect = NSRect(x: 0, y: 0, width: width, height: height)
        NSColor.systemTeal.setFill(); rect.fill()
        NSColor.systemOrange.setFill()
        NSBezierPath(ovalIn: rect.insetBy(dx: rect.width * 0.22, dy: rect.height * 0.22)).fill()
        NSColor.white.setFill()
        NSRect(x: 0, y: rect.height * 0.8, width: rect.width, height: rect.height * 0.06).fill()
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    @MainActor
    private func cells(_ view: ConversationView) -> [(Int, ConversationImageCell)] {
        guard let storage = view.transcript.textStorage else { return [] }
        var results: [(Int, ConversationImageCell)] = []
        storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            if let cell = (value as? NSTextAttachment)?.attachmentCell as? ConversationImageCell {
                results.append((range.location, cell))
            }
        }
        return results
    }

    @MainActor
    private func waitForImages(_ view: ConversationView, count: Int) async throws -> [(Int, ConversationImageCell)] {
        for _ in 0..<150 {
            let current = cells(view)
            if current.count == count, current.allSatisfy({ !$0.1.isLoading }) { return current }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Expected \(count) previews to finish. Found \(cells(view).count).")
        return cells(view)
    }

    @MainActor
    private func capture(_ view: NSView, name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["THOUGHTSTREAM_IMAGE_PREVIEW_DIR"] else { return }
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(
            to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
    }

    @MainActor
    func testImagesFitBothBubbleEdgesAndKeepSelectionThroughLoadAndResize() async throws {
        let view = ConversationView(frame: NSRect(x: 0, y: 0, width: 620, height: 860))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = view
        defer { window.close() }
        view.layoutSubtreeIfNeeded()
        let small = try png(width: 160, height: 90).base64EncodedString()
        let large = try png(width: 1800, height: 1000).base64EncodedString()
        let payload = #"{"type":"image","url":"data:image/png;base64,\#(small)","name":"Reference"}"#
        let reply = "Here is the large version.\n\n![Orange on teal](data:image/png;base64,\(large))\n\nThe white stripe is at the top."
        view.replace([StreamRecord(kind: "You", text: "Can you make this larger?", itemID: "u"),
                      StreamRecord(kind: "You", text: payload, itemID: "u"),
                      StreamRecord(kind: "Agent", text: reply, itemID: "a", isFinalResponse: true)])
        XCTAssertEqual(view.records.count, 3)
        XCTAssertFalse(view.transcript.string.contains("inspect in the stream"))
        XCTAssertFalse(view.transcript.string.contains("base64"))
        let selection = (view.transcript.string as NSString).range(of: "white stripe")
        XCTAssertNotEqual(selection.location, NSNotFound)
        view.transcript.setSelectedRange(selection)
        let loaded = try await waitForImages(view, count: 2)
        XCTAssertEqual(view.transcript.selectedRange(), selection)
        XCTAssertEqual(loaded.map { $0.1.accessibilityLabel() }, ["Open Reference", "Open Orange on teal"])
        let first = try XCTUnwrap(loaded.first), last = try XCTUnwrap(loaded.last)
        XCTAssertEqual(first.1.image?.size, NSSize(width: 160, height: 90))
        XCTAssertEqual(last.1.image?.size.width, 960)
        view.transcript.setSelectedRange(NSRange(location: 0, length: 0))
        let storage = try XCTUnwrap(view.transcript.textStorage)
        let layout = try XCTUnwrap(view.transcript.layoutManager as? ConversationLayoutManager)
        let container = try XCTUnwrap(view.transcript.textContainer)
        var widths: [CGFloat] = []
        for width: CGFloat in [620, 300, 820] {
            window.setContentSize(NSSize(width: width, height: 860))
            view.layoutSubtreeIfNeeded()
            layout.ensureLayout(for: container)
            for (position, cell) in loaded {
                var range = NSRange()
                _ = storage.attribute(.conversationBubble, at: position, longestEffectiveRange: &range,
                                      in: NSRange(location: 0, length: storage.length))
                let surface = try XCTUnwrap(layout.bubbleRect(forCharacterRange: range, in: container))
                let glyph = layout.glyphIndexForCharacter(at: position)
                let size = layout.attachmentSize(forGlyphAt: glyph)
                let frame = layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
                XCTAssertTrue(surface.insetBy(dx: -1, dy: -1).contains(frame), "Image \(frame) escapes its bubble \(surface)")
                XCTAssertGreaterThan(size.width, 20)
                XCTAssertLessThanOrEqual(size.width, surface.width - 2 * ConversationBubble.horizontalInset + 1)
                let image = try XCTUnwrap(cell.image)
                XCTAssertEqual(size.height, size.width * image.size.height / image.size.width, accuracy: 1)
                if !cell.isUser { widths.append(size.width) }
            }
            try capture(view, name: "inline-\(Int(width))")
        }
        XCTAssertLessThan(widths[1], widths[0])
        XCTAssertGreaterThan(widths[2], widths[1])
        var opened: [String] = []
        view.onOpenImage = { reference, _ in opened.append(reference.displayTitle) }
        let bounds = layout.boundingRect(forGlyphRange: NSRange(location: layout.glyphIndexForCharacter(at: last.0), length: 1), in: container)
        let origin = view.transcript.textContainerOrigin
        let location = view.transcript.convert(NSPoint(x: origin.x + bounds.midX, y: origin.y + bounds.midY), to: nil)
        func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        NSApp.postEvent(try mouse(.leftMouseUp), atStart: true)
        view.transcript.mouseDown(with: try mouse(.leftMouseDown))
        XCTAssertEqual(opened, ["Orange on teal"])
        view.transcript.setSelectedRange(NSRange(location: first.0, length: 1))
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
        view.transcript.keyDown(with: event)
        XCTAssertEqual(opened, ["Orange on teal", "Reference"])
    }

    @MainActor
    func testChatOnlyRestoresGeneratedImagesAndKeepsToolDetailsInActivity() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Mockup (A).png")
        let bytes = try png(width: 420, height: 250)
        try bytes.write(to: file)
        let generation: [String: Any] = ["type": "imageGeneration", "id": "g", "status": "completed",
            "revisedPrompt": "private tool metadata", "savedPath": file.path, "result": bytes.base64EncodedString()]
        let inline: [String: Any] = ["type": "imageGeneration", "id": "g2", "status": "completed",
            "result": bytes.base64EncodedString()]
        let viewItem: [String: Any] = ["type": "imageView", "id": "view", "path": file.path]
        let reply: [String: Any] = ["type": "agentMessage", "id": "a", "phase": "final_answer", "text": "Both versions are ready."]
        let items = [viewItem, generation, inline, reply]
        let session = Session(project: root, storageRoot: root)
        let column = ChatColumn()
        let window = NSWindow(contentViewController: column)
        window.isReleasedWhenClosed = false
        defer { session.stop(); window.close() }
        window.setContentSize(NSSize(width: 520, height: 800))
        column.display(session)
        column.setDisplayMode(.justChat)
        column.view.layoutSubtreeIfNeeded()
        session.receive(["method": "turn/started", "params": ["turn": ["id": "turn"]]])
        // The saved file is delivered twice. The inline result is only in the
        // completed turn, as can happen when reattaching to a running turn.
        for item in [viewItem, generation, generation, reply] {
            session.receive(["method": "item/completed", "params": ["item": item]])
        }
        session.receive(["method": "turn/completed", "params": ["turn": ["status": "completed", "items": items]]])
        _ = column.stream.recordsSnapshot()
        let view = column.conversation
        let current = try await waitForImages(view, count: 2)
        XCTAssertTrue(column.stream.view.isHidden)
        XCTAssertEqual(current.map { $0.1.image?.size.width }, [420, 420])
        XCTAssertEqual(current.first?.1.reference.source, file.path)
        XCTAssertEqual(view.records.map(\.kind), ["Image", "Image", "Agent"])
        XCTAssertTrue(view.transcript.string.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("Both versions are ready."))
        XCTAssertFalse(view.transcript.string.contains("private tool metadata"))
        XCTAssertFalse(view.transcript.string.contains("base64"))
        XCTAssertTrue(column.stream.records.contains { $0.kind == "Tool" && $0.text.contains("imageView") })
        let restored = ProjectHistory.records(turns: [["items": items]], createdAt: 0)
        XCTAssertEqual(restored.filter { $0.kind == "Image" }.map(\.text), view.records.dropLast().map(\.text))
        column.stream.replace(restored)
        let after = try await waitForImages(view, count: 2)
        XCTAssertEqual(after.map { $0.1.image?.size.width }, [420, 420])
        try capture(column.view, name: "just-chat")

        var failed = generation
        failed["status"] = "failed"
        column.stream.replace([viewItem, generation, failed].map { StreamRecord(kind: "Tool", text: Session.pretty($0)) })
        let legacy = try await waitForImages(view, count: 1)
        XCTAssertEqual(legacy.first?.1.reference.source, file.path)
        XCTAssertTrue(column.stream.records.allSatisfy { $0.kind == "Tool" })
        XCTAssertFalse(view.transcript.string.contains("revisedPrompt"))
    }

    @MainActor
    func testRestoredClaudeAndCodexPromptsShowImagesInContentOrder() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = ClaudeHistory.directory(root, root: root)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let id = UUID().uuidString
        let bytes = try png(width: 120, height: 80)
        let text = ["type": "text", "text": "Can you check this?"]
        let claude: [String: Any] = ["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": bytes.base64EncodedString()]]
        let row: [String: Any] = ["type": "user", "uuid": "u", "cwd": root.path, "message": ["content": [text, claude]]]
        try JSONSerialization.data(withJSONObject: row).write(to: folder.appendingPathComponent(id + ".jsonl"))
        let claudeRecords = try ClaudeHistory.transcript(id, project: root, root: root)
        let file = root.appendingPathComponent("literal%20name.png")
        try bytes.write(to: file)
        let codex: [String: Any] = ["type": "userMessage", "id": "u", "content": [text, ["type": "localImage", "path": file.path]]]
        let codexRecords = ProjectHistory.records(turns: [["items": [codex]]], createdAt: 0)
        for records in [claudeRecords, codexRecords] {
            let view = ConversationView(frame: NSRect(x: 0, y: 0, width: 500, height: 400))
            view.replace(records)
            let loaded = try await waitForImages(view, count: 1)
            XCTAssertEqual(view.records.map(\.kind), ["You", "You"])
            XCTAssertEqual(loaded.first?.1.image?.size.width, 120)
            XCTAssertTrue(loaded.first?.1.isUser == true)
            XCTAssertEqual(view.transcript.string.split(whereSeparator: \.isNewline).map(String.init), ["Can you check this?", "\u{fffc}"])
        }
        let reference = NativeImageReference(source: file.absoluteString)
        let original = try await NativeImageStore.shared.preview(for: reference, project: root)
        XCTAssertEqual(original.width, 120)
        try png(width: 160, height: 90).write(to: file, options: .atomic)
        let updated = try await NativeImageStore.shared.preview(for: reference, project: root)
        XCTAssertEqual(updated.width, 160)
    }

    @MainActor
    func testStreamedProjectImagesDoNotLeakAcrossChatsOrLoseText() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("first"), second = root.appendingPathComponent("second")
        for (index, project) in [first, second].enumerated() {
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            try png(width: 100 + index * 50, height: 90).write(to: project.appendingPathComponent("same name.png"))
        }
        let a = Session(project: first, storageRoot: root), b = Session(project: second, storageRoot: root)
        let column = ChatColumn()
        defer { a.stop(); b.stop() }
        let message = "![First](same%20name.png) then ![Again](<same name.png> \"Example\")"
        column.display(a)
        a.report(.prose, message, item: "old")
        _ = column.stream.recordsSnapshot()
        column.display(b)
        b.report(.prose, "Before\n![First](same%20", item: "new", delta: true)
        _ = column.stream.recordsSnapshot()
        b.report(.prose, "name.png) then ![Again](<same name.png> \"Example\")", item: "new", delta: true)
        _ = column.stream.recordsSnapshot()
        let view = column.conversation
        view.finalizeResponse(StreamRecord(kind: "Agent", text: "Before\n\(message)\nAfter", itemID: "new"))
        let loaded = try await waitForImages(view, count: 2)
        XCTAssertEqual(loaded.map { $0.1.image?.size.width }, [150, 150])
        XCTAssertEqual(loaded.map { $0.1.reference.title }, ["First", "Again"])
        XCTAssertEqual(view.transcript.string.trimmingCharacters(in: .whitespacesAndNewlines), "Before\n\u{fffc}\n then\n\u{fffc}\nAfter")
        column.display(a)
        let returned = try await waitForImages(view, count: 2)
        XCTAssertEqual(returned.map { $0.1.image?.size.width }, [100, 100])
    }

    @MainActor
    func testImageLoadingKeepsTheLineBeingReadOrFollowsTheLatestReply() async throws {
        let view = ConversationView(frame: NSRect(x: 0, y: 0, width: 500, height: 400))
        view.layoutSubtreeIfNeeded()
        let image = "data:image/png;base64," + (try png(width: 850, height: 650)).base64EncodedString()
        let records = (0..<35).map { StreamRecord(kind: "Agent", text: "Reading line \($0)") }
        view.replace([StreamRecord(kind: "Image", text: image)] + records)
        view.scroll.onScrollUp?()
        view.scroll.contentView.scroll(to: NSPoint(x: 0, y: 680))
        let original = view.scroll.documentVisibleRect
        let anchor = try XCTUnwrap(FeedTextScrollAnchor(document: view.transcript, viewport: original))
        let loaded = try await waitForImages(view, count: 1)
        XCTAssertNotNil(loaded.first?.1.image)
        XCTAssertFalse(view.followsLatest)
        XCTAssertGreaterThan(view.scroll.documentVisibleRect.minY, original.minY + 100)
        XCTAssertEqual(view.scroll.documentVisibleRect.minY, try XCTUnwrap(anchor.position(in: view.transcript)), accuracy: 1)

        view.replace([])
        view.replace(records + [StreamRecord(kind: "Image", text: image)])
        _ = try await waitForImages(view, count: 1)
        XCTAssertTrue(view.followsLatest)
        XCTAssertEqual(view.scroll.documentVisibleRect.maxY, view.transcript.bounds.maxY, accuracy: 2)
    }

    @MainActor
    func testRestoringActivityMidLoadDoesNotLeaveImagePending() async throws {
        let pane = StreamPane()
        let window = NSWindow(contentViewController: pane)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.setContentSize(NSSize(width: 640, height: 650))
        pane.view.layoutSubtreeIfNeeded()
        let image = "data:image/png;base64," + (try png(width: 240, height: 120)).base64EncodedString()
        pane.replace([StreamRecord(kind: "Image", text: image)])
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let table = try XCTUnwrap(descendants(pane.view).compactMap { $0 as? NSTableView }.first { $0.delegate === pane })
        func contents() throws -> [NSView] {
            let row = try XCTUnwrap(table.view(atColumn: 0, row: 0, makeIfNecessary: true))
            return descendants(try XCTUnwrap(descendants(row).compactMap { $0 as? NativeImageBlock }.first))
        }
        XCTAssertNil(try contents().compactMap { ($0 as? NSImageView)?.image }.first)
        pane.restoreViewState(pane.viewState)
        for _ in 0..<150 {
            let views = try contents()
            if let preview = views.compactMap({ ($0 as? NSImageView)?.image }).first {
                XCTAssertEqual(preview.size, NSSize(width: 240, height: 120))
                XCTAssertTrue(views.compactMap { $0 as? NSButton }.contains { $0.isEnabled && $0.title.hasPrefix("Open image") })
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Activity still shows a pending image after its scroll state was restored")
    }

    @MainActor
    func testMissingImageAndQueuedAttachmentPreserveControls() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let image = try ChatAttachment.importImage(.data(png(width: 180, height: 100)), directory: root)
        let id = UUID()
        let message = QueuedChat(id: id, text: "", attachments: [image], model: "fixture", effort: "high", tier: "default", createdAt: Date())
        var record = try XCTUnwrap(message.records.first)
        record.queuedMessageID = id.uuidString
        record.queuedStatus = "blocked"
        let view = ConversationView(frame: NSRect(x: 0, y: 0, width: 310, height: 450))
        view.images.project = root
        view.layoutSubtreeIfNeeded()
        view.replace([record, StreamRecord(kind: "Agent", text: "![Design](missing.png)\nPlease check the filename.")])
        let loaded = try await waitForImages(view, count: 2)
        XCTAssertNotNil(loaded.first?.1.image)
        XCTAssertNil(loaded.last?.1.image)
        XCTAssertEqual(loaded.last?.1.label, "Image unavailable")
        XCTAssertTrue(view.transcript.string.contains("Please check the filename."))
        let cancel = (view.transcript.string as NSString).range(of: "Cancel")
        XCTAssertNotEqual(cancel.location, NSNotFound)
        let link = try XCTUnwrap(view.transcript.textStorage?.attribute(.link, at: cancel.location, effectiveRange: nil) as? URL)
        var cancelled: UUID?
        view.onCancelQueuedChat = { cancelled = $0 }
        XCTAssertTrue(view.textView(view.transcript, clickedOnLink: link, at: cancel.location))
        XCTAssertEqual(cancelled, id)
        try capture(view, name: "queued")
        view.appearance = NSAppearance(named: .darkAqua)
        view.applyInterfaceStyle()
        try capture(view, name: "queued-dark")
    }

    @MainActor
    func testImageSyntaxPreservesNonImagesAndRecognizesFinalReplies() {
        func images(_ text: String, final: Bool = true) -> [NativeImageReference] {
            var renderer = NativeFeedRenderer(size: 15, analyses: [:])
            return renderer.render(StreamRecord(kind: "Agent", text: text, isFinalResponse: final)).compactMap {
                if case .image(let reference) = $0 { return reference }
                return nil
            }
        }
        for final in [false, true] {
            XCTAssertEqual(images("![Design](https://example.com/a.png?size=2#result)", final: final).first?.source, "https://example.com/a.png?size=2#result")
            XCTAssertEqual(images("![Picture](draft (1).png) ![B](file:///tmp/example.png)", final: final).map(\.title), ["Picture", "B"])
            XCTAssertEqual(images("Here it is.\n./image.jpg", final: final).first?.source, "./image.jpg")
            XCTAssertEqual(images("https://example.com/one.webp", final: final).count, 1)
            XCTAssertTrue(images("I made draft.png", final: final).isEmpty)
            XCTAssertTrue(images("`![q](test.png)`", final: final).isEmpty)
            XCTAssertTrue(images("~~~md\n![q](test.png)\n~~~", final: final).isEmpty)
            XCTAssertTrue(images("![unfinished](photo.png", final: final).isEmpty)
        }
        XCTAssertEqual(images("{\n \"type\":\"localImage\",\n \"path\":\"local file.png\"\n}").first?.source, "local file.png")
    }
}
