import AppKit
import XCTest
@testable import ThoughtStream

final class ConversationLinkTests: XCTestCase {
    @MainActor
    private func links(_ view: NSTextView) -> [(label: String, url: URL)] {
        let storage = view.textStorage!
        var links: [(String, URL)] = []
        storage.enumerateAttribute(.link, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            if let url = value as? URL {
                links.append(((storage.string as NSString).substring(with: range), url))
            }
        }
        return links
    }

    @MainActor
    func testRenderedDestinationsInLiveAndRestoredReplies() throws {
        let project = URL(filePath: "/tmp/Project with spaces", directoryHint: .isDirectory)
        let view = ConversationView(frame: .zero)
        view.images.project = project
        let markdown = """
        [Report](~/Desktop/Quarterly%20Report (2).pdf)
        [Table](</tmp/Résumé (draft).csv> "CSV")
        [Notes](./Notes%20%231.md#L12)
        [Source](Sources/Example.swift:9:5)
        [Literal](file:///tmp/100%25%20ready%2520today.txt)
        **[Read online](https://example.org/a_(b)/foo_bar?one=1&two=2#results)**
        """
        for final in [false, true] {
            view.replace([StreamRecord(kind: "Agent", text: markdown, isFinalResponse: final)])
            let found = links(view.transcript)
            XCTAssertEqual(found.map(\.label), ["Report", "Table", "Notes", "Source", "Literal", "Read online"])
            XCTAssertTrue(found.prefix(5).allSatisfy { $0.url.isFileURL })
            XCTAssertEqual(found.prefix(5).map { $0.url.path }, [
                FileManager.default.homeDirectoryForCurrentUser.path + "/Desktop/Quarterly Report (2).pdf",
                "/tmp/Résumé (draft).csv", project.path + "/Notes #1.md", project.path + "/Sources/Example.swift",
                "/tmp/100% ready%20today.txt"
            ])
            XCTAssertEqual(found.last?.url.absoluteString, "https://example.org/a_(b)/foo_bar?one=1&two=2#results")
        }
    }

    @MainActor
    func testBareWebAddressesAndMarkdownInCode() throws {
        let view = ConversationView(frame: .zero)
        let markdown = """
        See https://example.org/my_file_name?q=a%20b#result. Also <https://example.net/path_(a)>.
        /tmp/A_file_with spaces.pdf
        `[Example](https://example.com/inline)`
        ```
        [Example](https://example.com/fenced)
        ```
        [Unsupported](javascript:alert(1)) [Remote](file://server/share) [Bad](https://)
        [Forged](thoughtstream-queue://retry)
        """
        view.replace([StreamRecord(kind: "Agent", text: markdown, isFinalResponse: true)])
        XCTAssertEqual(links(view.transcript).map { $0.url.absoluteString },
                       ["https://example.org/my_file_name?q=a%20b#result", "https://example.net/path_(a)", "file:///tmp/A_file_with%20spaces.pdf"])
    }

    /// Deliver an ordinary single click at the real TextKit glyph. The last
    /// handoff to Launch Services is injected so no external app opens.
    @MainActor
    private func click(_ label: String, in view: NSTextView) throws {
        let window = try XCTUnwrap(view.window)
        let range = (view.string as NSString).range(of: label)
        XCTAssertNotEqual(range.location, NSNotFound)
        guard range.location != NSNotFound else { return }
        let layout = try XCTUnwrap(view.layoutManager)
        let container = try XCTUnwrap(view.textContainer)
        layout.ensureLayout(for: container)
        let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        let rect = layout.boundingRect(forGlyphRange: glyphs, in: container)
        let origin = view.textContainerOrigin
        let location = view.convert(NSPoint(x: origin.x + rect.midX, y: origin.y + rect.midY), to: nil)
        func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        let up = try mouse(.leftMouseUp)
        NSApp.postEvent(up, atStart: true)
        view.mouseDown(with: try mouse(.leftMouseDown))
        // A link may activate on mouse-down without tracking the release.
        // Don't let this synthetic release end a subsequent divider drag.
        // AppKit rounds timestamps to nanoseconds when queueing events.
        if let next = NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .eventTracking, dequeue: false),
           next.windowNumber == up.windowNumber, abs(next.timestamp - up.timestamp) < 0.000001 {
            _ = NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .eventTracking, dequeue: true)
        }
    }

    @MainActor
    func testSingleClickOpensDocumentBrowserAndImageFromStreamedReply() async throws {
        let project = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: project) }
        let desktop = project.appendingPathComponent("Desktop", isDirectory: true)
        try FileManager.default.createDirectory(at: desktop, withIntermediateDirectories: true)
        let report = desktop.appendingPathComponent("Résumé (2).txt")
        try "Test file".write(to: report, atomically: true, encoding: .utf8)
        let file = desktop.appendingPathComponent("Draft #1 (A).png")
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aD1sAAAAASUVORK5CYII="))
        try png.write(to: file)
        let browser = try XCTUnwrap(URL(string: "https://example.org/a_(b)?name=a%20b&x=1#top"))
        let view = ConversationView(frame: NSRect(x: 0, y: 0, width: 580, height: 480))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = view
        defer { window.close() }
        view.layoutSubtreeIfNeeded()
        view.images.project = project
        let text = "Here’s the [Document](\(report.path)), [Website](\(browser.absoluteString)) and [Picture](Desktop/Draft%20%231%20(A).png)."
        view.append(StreamRecord(kind: "Agent", text: String(text.prefix(23)), itemID: "a"), merging: true)
        view.append(StreamRecord(kind: "Agent", text: String(text.dropFirst(23)), itemID: "a"), merging: true)
        XCTAssertEqual(links(view.transcript).map(\.label), ["Document", "Website", "Picture"])
        view.finalizeResponse(StreamRecord(kind: "Agent", text: text, itemID: "a"))
        var opened: [URL] = []
        var images: [NativeImageReference] = []
        let handoffs = expectation(description: "Each click opens exactly one target")
        handoffs.expectedFulfillmentCount = 3
        view.linkOpener.openURL = { opened.append($0); handoffs.fulfill() }
        view.linkOpener.failure = { url, _ in XCTFail("Failed to open \(url)") }
        view.linkOpener.reveal = { XCTFail("Unexpected reveal of \($0)") }
        view.onOpenImage = { reference, preview in
            images.append(reference)
            XCTAssertEqual(preview.size.width, 1)
            handoffs.fulfill()
        }
        // Click immediately, before the asynchronous thumbnail has finished.
        try click("Picture", in: view.transcript)
        try click("Document", in: view.transcript)
        try click("Website", in: view.transcript)
        await fulfillment(of: [handoffs], timeout: 3)
        XCTAssertEqual(Set(opened), [report, browser])
        XCTAssertEqual(images.map(\.source), [file.absoluteString])
        XCTAssertEqual(images.map(\.title), ["Picture"])
    }
}

extension ConversationLinkTests {
    @MainActor
    func testBothPanesUseTheCurrentProjectEvenIfAReplyDidNotStream() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let column = ChatColumn()
        let window = NSWindow(contentViewController: column)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.setContentSize(NSSize(width: 630, height: 850))
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        for name in ["first", "second"] {
            let project = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            let file = project.appendingPathComponent("read me.md")
            try name.write(to: file, atomically: true, encoding: .utf8)
            let session = Session(project: project, storageRoot: root)
            defer { session.stop() }
            column.display(session)
            column.stream.finalizeResponse(StreamRecord(kind: "Agent", text: "Check [Notes](read%20me.md).", itemID: name))
            column.view.layoutSubtreeIfNeeded()
            XCTAssertEqual(links(column.conversation.transcript).map(\.url), [file])
            let table = try XCTUnwrap(descendants(column.stream.view).compactMap { $0 as? NSTableView }.first { $0.delegate === column.stream })
            let row = try XCTUnwrap(table.view(atColumn: 0, row: 0, makeIfNecessary: true))
            let activity = try XCTUnwrap(descendants(row).compactMap { $0 as? NativeFeedTextView }.first)
            XCTAssertEqual(links(activity).map(\.url), [file])
            let clicked = expectation(description: "Activity opens the current project's file")
            activity.linkOpener.openURL = { url in XCTAssertEqual(url, file); clicked.fulfill() }
            activity.linkOpener.failure = { url, _ in XCTFail("Unexpected failure for \(url)") }
            try click("Notes", in: activity)
            await fulfillment(of: [clicked], timeout: 2)
        }
    }

    @MainActor
    func testMissingFilesUnsupportedTypesAndExecutableLinks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let document = root.appendingPathComponent("example.unknown-extension")
        let script = root.appendingPathComponent("example.command")
        let missing = root.appendingPathComponent("gone.pdf")
        for file in [document, script] { try Data().write(to: file) }
        let view = ConversationView(frame: .zero)
        let results = expectation(description: "Two Finder reveals, one missing file and one browser error")
        results.expectedFulfillmentCount = 4
        var opened: [URL] = [], revealed: [URL] = [], failed: [URL] = []
        view.linkOpener.openURL = { opened.append($0); throw CocoaError(.fileReadUnsupportedScheme) }
        view.linkOpener.reveal = { revealed.append($0); results.fulfill() }
        view.linkOpener.failure = { url, _ in failed.append(url); results.fulfill() }
        let web = try XCTUnwrap(URL(string: "https://example.org/"))
        for target in [document, script, missing, web] {
            XCTAssertTrue(view.textView(view.transcript, clickedOnLink: target.absoluteString as NSString, at: 0))
        }
        await fulfillment(of: [results], timeout: 2)
        XCTAssertEqual(Set(opened), [document, web])
        XCTAssertEqual(Set(revealed), [document, script])
        XCTAssertEqual(Set(failed), [missing, web])
    }

    func testDestinationFormsAndRejectedSchemes() throws {
        let project = URL(filePath: "/tmp/My Project", directoryHint: .isDirectory)
        for (source, path) in [
            ("file://localhost/tmp/Résumé%20(1).pdf", "/tmp/Résumé (1).pdf"),
            ("sandbox:/tmp/a%20b%23c.png", "/tmp/a b#c.png"),
            ("/tmp/designer's 100% final.pdf", "/tmp/designer's 100% final.pdf"),
            ("README.md", "/tmp/My Project/README.md"),
            ("Main.swift:12:3", "/tmp/My Project/Main.swift"),
            ("../A%20B.md#L15-L17", "/tmp/A B.md"),
            ("./Note%23L5", "/tmp/My Project/Note#L5")
        ] {
            let url = try XCTUnwrap(FeedLink(source)?.url(in: project), source)
            XCTAssertEqual(url.path, path)
            XCTAssertEqual(FeedLink.clickedURL(url as NSURL), url)
        }
        XCTAssertEqual(FeedLink("example.org/a/b")?.url(in: project)?.absoluteString, "https://example.org/a/b")
        XCTAssertEqual(FeedLink("//example.com/a.png")?.url(in: project)?.absoluteString, "https://example.com/a.png")
        XCTAssertEqual(FeedLink("mailto:hello@example.com")?.url(in: nil)?.scheme, "mailto")
        XCTAssertNil(FeedLink("relative.md")?.url(in: nil))
        for raw in ["", "#fragment", "https://", "http://bad host/x", "file://server/share/file.txt",
                    "file:////server/share/x.pdf", "file:relative", "javascript:alert(1)",
                    "data:text/html,foo", "thoughtstream-queue://retry", "x-apple.systempreferences:foo", "/tmp/a%00b"] {
            XCTAssertNil(FeedLink.clickedURL(raw, project: project), raw)
        }
    }
}

extension ConversationLinkTests {
    @MainActor
    func testUndecodableImagesCanStillOpenTheirOriginalAndWebLinksStayPrivate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("not supported.png")
        try Data("unsupported".utf8).write(to: file)
        let view = ConversationView(frame: .zero)
        view.images.project = root
        view.replace([StreamRecord(kind: "Agent", text: "![Draft](not%20supported.png)")])
        let preview = await view.images.preview(for: file.absoluteString)
        XCTAssertNil(preview)
        let storage = try XCTUnwrap(view.transcript.textStorage)
        let index = (storage.string as NSString).range(of: "\u{fffc}").location
        guard index != NSNotFound else { return XCTFail("Missing image attachment") }
        let attachment = try XCTUnwrap(storage.attribute(.attachment, at: index, effectiveRange: nil) as? NSTextAttachment)
        let cell = try XCTUnwrap(attachment.attachmentCell as? ConversationImageCell)
        XCTAssertFalse(cell.isLoading)
        XCTAssertTrue(cell.descriptionForUser.contains("Open original"))
        let web = try XCTUnwrap(URL(string: "https://example.org/image.png?size=full#detail"))
        let remote = NativeImageReference(source: web.absoluteString)
        let unavailable = ConversationImageCell(reference: remote, isUser: false, preview: nil, isLoading: false)
        let opened = expectation(description: "Both originals opened")
        opened.expectedFulfillmentCount = 2
        var urls: [URL] = []
        view.linkOpener.openURL = { urls.append($0); opened.fulfill() }
        view.linkOpener.failure = { url, _ in XCTFail("Unexpected failure for \(url)") }
        view.textView(view.transcript, clickedOn: cell, in: .zero, at: index)
        view.textView(view.transcript, clickedOn: unavailable, in: .zero, at: index)
        await fulfillment(of: [opened], timeout: 2)
        XCTAssertEqual(Set(urls), [file, web])
        XCTAssertNil(NativeImageReference(source: "data:image/png;base64,broken").originalURL(in: root))
        var renderer = NativeFeedRenderer(size: 15, analyses: [:], project: root)
        let blocks = renderer.render(StreamRecord(kind: "Agent", text: "[Online image](\(web.absoluteString))"))
        XCTAssertFalse(blocks.contains { if case .image = $0 { return true }; return false }, "An ordinary web link must not fetch the remote image")
    }
}
