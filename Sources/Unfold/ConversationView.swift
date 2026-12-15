import AppKit

/// The readable exchange stays beside the composer while the full activity
/// stream can be inspected independently. It never owns or mutates session data.
@MainActor
final class ConversationView: NativeFeedCard, NSTextViewDelegate {
    var onRetryQueuedChat: (() -> Void)?
    var onCancelQueuedChat: ((UUID) -> Void)?
    var onAnswerQueuedChatLocally: ((UUID) -> Void)?
    var onOpenImage: ((NativeImageReference, NSImage) -> Void)?
    var linkOpener = FeedLinkOpener()
    let images = ConversationImages()
    let transcript: NSTextView
    private var revealState = StreamTextRevealState(text: "")
    private var textAnimator: StreamTextAnimator?
    let scroll = NativeFeedScrollView()
    private lazy var scrollMotion = FeedScrollMotion(scroll)
    private let latest = NSButton(title: "Latest ↓", target: nil, action: nil)
    private let empty = NSTextField(labelWithString: "Send a message to start the conversation.")
    /// Earlier messages dissolve beneath the heading instead of being cut by it.
    private let topFade = ConversationEdgeFade(edge: .top)
    let working = ConversationWorkingIndicator()
    private var scrollBottom: NSLayoutConstraint!
    private let contentInset = NSSize(width: PaneSpacing.textInset, height: 16)
    private var feed = FeedBuffer()
    private var starts: [Int] = []
    /// The first record that is typeset. A very long chat shows its recent
    /// part at once; earlier messages are typeset as the reader scrolls up to
    /// them, so opening it does not wait on years of conversation.
    private(set) var firstRendered = 0
    private static let fullTranscriptBytes = 120_000
    private static let fullTranscriptMessages = 160
    private static let pageBytes = 12_000
    private static let pageMessages = 40
    private(set) var followsLatest = true
    private var positionObserver: NSObjectProtocol?
    private var positionUpdatePending = false
    private var updating = false
    private var lastViewportSize = NSSize.zero
    private var resizeAnchor: FeedTextScrollAnchor?
    private var resizeAnchorExpiry: DispatchWorkItem?
    var records: [StreamRecord] { feed.records }
    /// A scale or presentation change affects the formatted messages only.
    /// Keep the same window of records so selection offsets stay meaningful.
    func rerender() {
        guard !feed.records.isEmpty else { return }
        show(feed, preservingPosition: true, reformatting: true)
    }
    /// Set by a cramped pane; 1 restores the regular reading size.
    var textScale: CGFloat = 1 {
        didSet {
            guard textScale != oldValue else { return }
            rerender()
        }
    }

    override init(frame frameRect: NSRect) {
        let storage = NSTextStorage()
        let layout = ConversationLayoutManager()
        let container = ConversationTextContainer(containerSize: NSSize(width: 1, height: CGFloat.greatestFiniteMagnitude))
        storage.addLayoutManager(layout); layout.addTextContainer(container)
        let text = ConversationTranscriptView(frame: .zero, textContainer: container)
        transcript = text
        super.init(frame: frameRect)
        // Selecting everything means every message, typeset or not.
        text.onSelectAll = { [weak self] in self?.renderEarlier(self?.firstRendered ?? 0) }
        text.onOpenImage = { [weak self] in self?.openImage($0) }
        images.onLoad = { [weak self] source, image in self?.imageDidLoad(source, image: image) }
        transcript.delegate = self
        radius = 0; fill = FeedPalette.canvas; drawsBorder = false
        let title = NSTextField(labelWithString: "Conversation")
        title.font = Typography.section
        title.textColor = FeedPalette.muted
        latest.bezelStyle = .inline; latest.controlSize = .small; latest.font = Typography.caption
        latest.target = self; latest.action = #selector(showLatest)
        latest.toolTip = "Follow the latest message in this conversation"
        latest.setAccessibilityLabel("Show latest conversation message")
        latest.isHidden = true
        empty.font = Typography.interface; empty.textColor = FeedPalette.muted
        empty.lineBreakMode = .byWordWrapping; empty.maximumNumberOfLines = 0
        // The empty hint must wrap rather than widen a restored split pane.
        empty.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        transcript.isEditable = false; transcript.isSelectable = true
        // Keep the foreground specified by each bubble. AppKit's default
        // link color would override the white Retry and Cancel labels.
        transcript.linkTextAttributes = [.underlineStyle: NSUnderlineStyle.single.rawValue, .cursor: NSCursor.pointingHand]
        transcript.drawsBackground = false
        transcript.isVerticallyResizable = true; transcript.isHorizontallyResizable = false
        transcript.minSize = .zero; transcript.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        transcript.autoresizingMask = [.width]
        transcript.textContainer?.widthTracksTextView = true
        transcript.textContainerInset = contentInset
        transcript.textContainer?.lineFragmentPadding = 0
        transcript.setAccessibilityLabel("Conversation messages and assistant replies")
        scroll.documentView = transcript; scroll.drawsBackground = false
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.setAccessibilityLabel("Conversation history")
        scroll.onScrollUp = { [weak self] in self?.pauseFollowing() }
        scroll.onUserScroll = { [weak self] in
            self?.resizeAnchor = nil; self?.resizeAnchorExpiry?.cancel(); self?.resizeAnchorExpiry = nil
        }
        scroll.onWillResize = { [weak self] in
            guard let self, !self.updating, !self.followsLatest || self.transcript.selectedRange().length > 0 else { return }
            if self.resizeAnchor?.isAttached(to: self.transcript) == true { return }
            self.resizeAnchor = FeedTextScrollAnchor(document: self.transcript, viewport: self.scroll.documentVisibleRect)
        }
        scroll.contentView.postsBoundsChangedNotifications = true
        positionObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.schedulePositionUpdate() }
        }
        working.isHidden = true
        for child in [title, latest, scroll, topFade, empty, working] { child.translatesAutoresizingMaskIntoConstraints = false; addSubview(child) }
        // The find bar floats over the same edge; leave it clear.
        scroll.onFindBarVisibility = { [weak self] visible in self?.topFade.isHidden = visible }
        scrollBottom = scroll.bottomAnchor.constraint(equalTo: bottomAnchor)
        // A short pane collapses this entire section, including its heading.
        scrollBottom.priority = .init(999)
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: contentInset.width), title.topAnchor.constraint(equalTo: topAnchor, constant: contentInset.height),
            latest.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -contentInset.width), latest.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 8), scrollBottom,
            topFade.leadingAnchor.constraint(equalTo: scroll.leadingAnchor), topFade.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            topFade.topAnchor.constraint(equalTo: scroll.topAnchor), topFade.heightAnchor.constraint(equalToConstant: 12),
            working.leadingAnchor.constraint(equalTo: leadingAnchor, constant: contentInset.width), working.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -contentInset.width),
            working.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -ConversationWorkingIndicator.bottomMargin), working.heightAnchor.constraint(equalToConstant: ConversationWorkingIndicator.height),
            empty.leadingAnchor.constraint(equalTo: leadingAnchor, constant: contentInset.width), empty.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -contentInset.width), empty.topAnchor.constraint(equalTo: scroll.topAnchor, constant: contentInset.height)
        ])
    }
    required init?(coder: NSCoder) { fatalError("Not implemented") }
    func find(next: Bool = false) {
        // Find looks through the whole conversation.
        renderEarlier(firstRendered)
        transcript.usesFindBar = true
        window?.makeFirstResponder(transcript)
        let command = NSMenuItem()
        command.tag = Int((next ? NSFindPanelAction.next : .showFindPanel).rawValue)
        transcript.performFindPanelAction(command)
    }
    deinit { if let positionObserver { NotificationCenter.default.removeObserver(positionObserver) } }

    /// Shows a typing indicator beneath the latest message while a turn runs,
    /// so work in progress is visible even when no reply text is streaming.
    /// `detail` describes the current activity and returns nil once the turn ends.
    func setWorking(_ isWorking: Bool, detail: @escaping () -> String?) {
        working.detail = detail
        working.onFinished = { [weak self] in self?.setWorking(false, detail: { nil }) }
        guard isWorking == working.isHidden else { working.refresh(); return }
        working.isHidden = !isWorking
        scrollBottom.constant = isWorking ? -(ConversationWorkingIndicator.height + ConversationWorkingIndicator.bottomMargin + 4) : 0
        if isWorking { working.start() } else { working.stop() }
        needsLayout = true
    }

    /// Messages, replies, and the one kind of error that ends a conversation
    /// until the account can be used again. `previous` is the message shown
    /// just before: a provider can give that error as a reply as well.
    static func includes(_ record: StreamRecord, after previous: StreamRecord? = nil) -> Bool {
        if [StreamKind.user.rawValue, StreamKind.prose.rawValue, StreamKind.image.rawValue].contains(record.kind) { return true }
        return UsageLimitNotice.isShown(record) && previous?.text != record.text
    }

    func replace(_ records: [StreamRecord], preservingPosition: Bool = false) {
        if records.isEmpty { images.reset() }
        var updated = FeedBuffer()
        for original in records {
            var record = original
            if !Self.includes(original, after: updated.records.last) {
                // Older imported histories saved imageGeneration as a tool.
                // Show only its output, keeping the original activity intact.
                guard original.kind == StreamKind.tool.rawValue, original.text.contains("\"imageGeneration\""),
                      let item = NativeJSON.parse(original.text), item["type"]?.string == "imageGeneration",
                      let image = NativeImageReference.detect(item) else { continue }
                record.kind = StreamKind.image.rawValue
                record.text = image.source
            }
            // Restored user content blocks share a provider ID. Only assistant
            // deltas should be joined, never a prompt and its image payloads.
            updated.append(record, merging: record.kind == StreamKind.prose.rawValue)
        }
        show(updated, preservingPosition: preservingPosition, reformatting: false)
    }

    private func show(_ updated: FeedBuffer, preservingPosition: Bool, reformatting: Bool) {
        guard let storage = transcript.textStorage else { return }
        resizeAnchorExpiry?.cancel(); resizeAnchorExpiry = nil
        let oldPosition = scroll.contentView.bounds.origin
        let wasFollowing = followsLatest
        let selection = transcript.selectedRange()
        if reformatting, !wasFollowing || selection.length > 0 {
            resizeAnchor = resizeAnchor ?? FeedTextScrollAnchor(document: transcript, viewport: scroll.documentVisibleRect)
        } else { resizeAnchor = nil }
        let unchanged = reformatting ? firstRendered : zip(feed.records, updated.records).prefix { $0 == $1 }.count
        let contentChanged = reformatting || unchanged != feed.records.count || unchanged != updated.records.count
        feed = updated
        if !preservingPosition { scrollMotion.cancel() }
        updating = true
        if contentChanged {
            textAnimator?.stop(); textAnimator = nil
            let start: Int
            var from = unchanged
            if starts.isEmpty || (!reformatting && firstRendered > 0 && unchanged <= firstRendered) {
                // Nothing is typeset yet, or the change reaches above what is:
                // begin again from the recent part of the conversation.
                let tail = Self.tailStart(feed.records)
                firstRendered = preservingPosition && !starts.isEmpty ? min(firstRendered, tail) : tail
                from = firstRendered; start = 0; starts = []
            } else {
                let kept = unchanged - firstRendered
                start = kept < starts.count ? starts[kept] : storage.length
                starts = Array(starts.prefix(kept))
            }
            let suffix = NSMutableAttributedString(string: "")
            for record in feed.records.dropFirst(from) {
                starts.append(start + suffix.length)
                suffix.append(render(record))
            }
            // Never empty the text view between queue updates: that lets AppKit
            // collapse its document and clamp the viewport back to the top.
            storage.beginEditing()
            storage.replaceCharacters(in: NSRange(location: start, length: storage.length - start), with: suffix)
            storage.endEditing()
            revealState = StreamTextRevealState(text: transcript.string)
        }
        followsLatest = preservingPosition ? wasFollowing : true
        latest.isHidden = followsLatest
        if preservingPosition, NSMaxRange(selection) <= transcript.string.utf16.count { transcript.setSelectedRange(selection) }
        finishUpdate(animated: preservingPosition && !reformatting)
        if let y = resizeAnchor?.position(in: transcript) {
            scroll.contentView.scroll(to: NSPoint(x: oldPosition.x, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
        } else if preservingPosition && !wasFollowing {
            scroll.contentView.scroll(to: oldPosition); scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    func append(_ record: StreamRecord, merging: Bool, resumeFollowing: Bool = true) {
        guard Self.includes(record, after: feed.records.last), let storage = transcript.textStorage else { return }
        textAnimator?.stop()
        let row = feed.append(record, merging: merging) - firstRendered
        let isNew = row >= starts.count
        updating = true
        storage.beginEditing()
        if row < starts.count {
            let start = starts[row]
            storage.replaceCharacters(in: NSRange(location: start, length: storage.length - start), with: render(feed.records[row + firstRendered]))
        } else {
            starts.append(storage.length); storage.append(render(record))
        }
        storage.endEditing()
        if record.kind == StreamKind.user.rawValue {
            if isNew && resumeFollowing {
                // Sending starts a new exchange, even after reading or selecting
                // older replies. Bring that message and its response into view.
                scrollMotion.cancel()
                followsLatest = true; latest.isHidden = true
                transcript.setSelectedRange(NSRange(location: storage.length, length: 0))
            }
            textAnimator = nil; revealState = StreamTextRevealState(text: transcript.string)
        } else {
            revealState.append(transcript.string, at: ProcessInfo.processInfo.systemUptime)
            textAnimator = StreamTextAnimator(view: transcript, state: revealState)
            textAnimator?.start()
        }
        finishUpdate(animated: true)
    }

    /// Re-typesets every message in the current style, keeping the reading position.
    func applyInterfaceStyle() {
        working.updateColors()
        topFade.needsDisplay = true
        let all = feed.records
        // Keep the first message's offset so replace() rewrites, not appends.
        feed = FeedBuffer(); starts = Array(starts.prefix(1))
        replace(all, preservingPosition: true)
        needsDisplay = true
    }

    func finalizeResponse(_ response: StreamRecord) {
        var finalized = feed
        finalized.finalizeResponse(response)
        replace(finalized.records, preservingPosition: true)
    }

    private func render(_ record: StreamRecord) -> NSAttributedString {
        let result = NSMutableAttributedString(string: "")
        let isUser = record.kind == StreamKind.user.rawValue
        if isUser, let status = record.queuedStatus {
            result.append(QueuedChatPresentation.label(status: status, detail: record.queuedDetail, messageID: record.queuedMessageID))
        }
        let isNotice = UsageLimitNotice.isShown(record)
        if record.kind == StreamKind.error.rawValue { result.append(UsageLimitNotice.heading()) }
        let body = result.length
        var renderer = NativeFeedRenderer(size: max(9, (Typography.conversation.pointSize * textScale).rounded()), analyses: [:], project: images.project)
        var afterImage = false
        for block in renderer.render(record) {
            if afterImage {
                result.append(NSAttributedString(string: "\n", attributes: [.font: NSFont.systemFont(ofSize: 1)]))
                afterImage = false
            }
            switch block {
            case .text(let text), .prose(let text, _), .code(let text, _, _): result.append(text)
            case .image(let reference):
                if result.length > body, !result.string.hasSuffix("\n") {
                    result.append(NSAttributedString(string: "\n"))
                }
                let cell = images.cell(for: reference, isUser: isUser)
                let style = NSMutableParagraphStyle()
                style.paragraphSpacingBefore = result.length > body ? 8 : 0
                style.paragraphSpacing = 4
                let preview = NSMutableAttributedString(attachment: cell.makeAttachment())
                preview.addAttributes([.font: NSFont.systemFont(ofSize: 1), .paragraphStyle: style,
                                       .toolTip: cell.descriptionForUser],
                                      range: NSRange(location: 0, length: preview.length))
                result.append(preview)
                afterImage = true
            case .html(let source): result.append(NSAttributedString(string: source, attributes: [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)]))
            case .header: break
            }
        }
        let messageRange = NSRange(location: 0, length: result.length)
        if isNotice {
            // The heading carries the warning; the message itself stays easy to read.
            result.addAttribute(.foregroundColor, value: FeedPalette.text, range: NSRange(location: body, length: result.length - body))
            UsageLimitNotice.linkAddresses(in: result)
        }
        if isUser {
            // Syntax and links remain readable on the outgoing blue surface.
            result.addAttribute(.foregroundColor, value: NSColor.white, range: messageRange)
        }
        result.addAttribute(.conversationBubble, value: ConversationBubble(isUser: isUser, naturalWidth: ceil(Self.naturalWidth(of: result))), range: messageRange)
        let gap = NSMutableParagraphStyle()
        gap.minimumLineHeight = ConversationBubble.verticalInset; gap.maximumLineHeight = ConversationBubble.verticalInset
        gap.paragraphSpacing = ConversationBubble.verticalInset
        result.append(NSAttributedString(string: "\n\n", attributes: [.font: NSFont.systemFont(ofSize: 6), .paragraphStyle: gap]))
        // Reserve layout space above the surface as well as below it, so the
        // first rounded bubble is not clipped by the text container's top edge.
        let top = NSMutableParagraphStyle()
        top.minimumLineHeight = ConversationBubble.verticalInset; top.maximumLineHeight = ConversationBubble.verticalInset
        let padded = NSMutableAttributedString(string: "\n", attributes: [.font: NSFont.systemFont(ofSize: 6), .paragraphStyle: top])
        padded.append(result)
        return padded
    }

    /// Resolve the current attachment positions, not offsets captured before
    /// a streamed rewrite, a queue update or an earlier page was inserted.
    private func imageDidLoad(_ source: String, image: NSImage?) {
        guard let storage = transcript.textStorage else { return }
        let all = NSRange(location: 0, length: storage.length)
        var matches: [(NSRange, ConversationImageCell)] = []
        storage.enumerateAttribute(.attachment, in: all) { value, range, _ in
            guard let cell = (value as? NSTextAttachment)?.attachmentCell as? ConversationImageCell,
                  cell.isLoading, cell.reference.source == source else { return }
            matches.append((range, cell))
        }
        guard !matches.isEmpty else { return }
        let follow = followsLatest && transcript.selectedRange().length == 0
        let anchor = follow ? nil : FeedTextScrollAnchor(document: transcript, viewport: scroll.documentVisibleRect)
        updating = true
        defer { updating = false }
        storage.beginEditing()
        var messages = Set<NSRange>()
        for (range, cell) in matches {
            var message = NSRange()
            _ = storage.attribute(.conversationBubble, at: range.location, longestEffectiveRange: &message, in: all)
            messages.insert(message)
            let loaded = ConversationImageCell(reference: cell.reference, isUser: cell.isUser, preview: image, isLoading: false)
            storage.addAttributes([.attachment: loaded.makeAttachment(), .toolTip: loaded.descriptionForUser], range: range)
        }
        for range in messages {
            guard let bubble = storage.attribute(.conversationBubble, at: range.location, effectiveRange: nil) as? ConversationBubble else { continue }
            let width = ceil(Self.naturalWidth(of: storage.attributedSubstring(from: range)))
            storage.addAttribute(.conversationBubble, value: ConversationBubble(isUser: bubble.isUser, naturalWidth: width), range: range)
        }
        storage.endEditing()
        guard scroll.contentSize.width >= 1 else { return }
        sizeTranscript()
        if follow { scrollToLatest(animated: false) }
        else if let y = anchor?.position(in: transcript) {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    private func openImage(_ cell: ConversationImageCell) {
        if let image = cell.image, let onOpenImage { onOpenImage(cell.reference, image) }
        else { openOriginal(cell.reference) }
    }

    private func openOriginal(_ reference: NativeImageReference) {
        Task { [weak self, images, project = images.project] in
            let preview = await images.preview(for: reference.source)
            guard let self, images.project == project else { return }
            if let preview, let onOpenImage = self.onOpenImage { onOpenImage(reference, preview) }
            else if let url = reference.originalURL(in: project) { self.linkOpener.open(url, from: self.transcript) }
        }
    }

    func textView(_ textView: NSTextView, clickedOn cell: NSTextAttachmentCellProtocol, in cellFrame: NSRect, at charIndex: Int) {
        if let cell = cell as? ConversationImageCell { openImage(cell) }
    }
    /// One typesetter measures every message. `boundingRect` builds and
    /// discards its own for each call, which dominated opening a long chat.
    private static let widthStorage = NSTextStorage()
    private static let widthLayout: NSLayoutManager = {
        let layout = NSLayoutManager()
        let container = NSTextContainer(containerSize: NSSize(width: 10_000, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.backgroundLayoutEnabled = false
        layout.addTextContainer(container)
        widthStorage.addLayoutManager(layout)
        return layout
    }()
    /// The width a message takes when nothing wraps it.
    static func naturalWidth(of message: NSAttributedString) -> CGFloat {
        guard message.length > 0, let container = widthLayout.textContainers.first else { return 0 }
        widthStorage.setAttributedString(message)
        widthLayout.ensureLayout(for: container)
        let width = widthLayout.usedRect(for: container).maxX
        widthStorage.setAttributedString(NSAttributedString())
        return width
    }
    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        if let url = link as? URL, url.scheme == "thoughtstream-queue" {
            let message = UUID(uuidString: url.lastPathComponent)
            switch url.host {
            case "cancel": if let message { onCancelQueuedChat?(message) }
            case "local": if let message { onAnswerQueuedChatLocally?(message) }
            case "retry": onRetryQueuedChat?()
            default: break
            }
            return true
        }
        guard let url = FeedLink.clickedURL(link, project: images.project) else { return true }
        guard var image = NativeImageReference.linkedFile(url, title: "Image") else {
            linkOpener.open(url, from: textView)
            return true
        }
        if let storage = textView.textStorage, charIndex >= 0, charIndex < storage.length {
            var range = NSRange()
            _ = storage.attribute(.link, at: charIndex, effectiveRange: &range)
            image.title = (storage.string as NSString).substring(with: range)
        }
        openOriginal(image)
        return true
    }
    private func finishUpdate(animated: Bool = false) {
        empty.isHidden = !records.isEmpty
        // Before the pane has a width there is nothing to wrap to: typesetting
        // now would be thrown away. `layout()` sizes the transcript once it does.
        guard scroll.contentSize.width >= 1 else { updating = false; return }
        sizeTranscript()
        if followsLatest && transcript.selectedRange().length == 0 { scrollToLatest(animated: animated) }
        renderEarlierIfNearTop()
        updating = false
    }

    /// Ordinary conversations open whole. For long histories, format a
    /// page at a time. A run of short replies and a few very long ones
    /// should both open promptly. Never split a message across pages.
    static func tailStart(_ records: [StreamRecord]) -> Int {
        if records.count <= fullTranscriptMessages {
            var bytes = 0
            for record in records {
                bytes += record.text.utf8.count
                if bytes >= fullTranscriptBytes { break }
            }
            if bytes < fullTranscriptBytes { return 0 }
        }
        return pageStart(records, before: records.count)
    }

    private static func pageStart(_ records: [StreamRecord], before end: Int) -> Int {
        let limit = max(0, end - pageMessages)
        var bytes = 0
        for index in (limit..<end).reversed() {
            bytes += records[index].text.utf8.count
            if bytes >= pageBytes, end - index >= 2 { return index }
        }
        return limit
    }

    /// Resizing a text view rewraps its entire storage. While following the
    /// latest reply, keep several screens of already-formatted messages and
    /// let the normal scroll, Find and Select All paths bring older ones back.
    /// A reader or a selection always keeps the original character coordinates.
    func prepareForWidthChange() {
        guard !updating, followsLatest, !scrollMotion.isAnimating, starts.count > 1,
              transcript.selectedRange().length == 0, !scroll.isFindBarVisible,
              lastViewportSize.width > 0, let storage = transcript.textStorage else { return }
        let screen = max(600, lastViewportSize.height)
        let height = transcript.bounds.height
        guard height > 6 * screen, scroll.documentVisibleRect.maxY >= height - 8,
              let layout = transcript.layoutManager, let container = transcript.textContainer else { return }
        let point = NSPoint(x: 0, y: height - 4 * screen - transcript.textContainerOrigin.y)
        let glyph = layout.glyphIndex(for: point, in: container)
        guard glyph < layout.numberOfGlyphs else { return }
        let character = layout.characterIndexForGlyph(at: glyph)
        guard let discard = starts.lastIndex(where: { $0 <= character }), discard > 0 else { return }
        let prefix = starts[discard]
        updating = true
        textAnimator?.stop(); textAnimator = nil
        resizeAnchor = nil
        starts = starts.dropFirst(discard).map { $0 - prefix }
        firstRendered += discard
        storage.deleteCharacters(in: NSRange(location: 0, length: prefix))
        revealState = StreamTextRevealState(text: transcript.string)
        updating = false
    }

    /// A single resize can post several bounds changes with intermediate
    /// sizes. Read the final viewport once after layout settles.
    private func schedulePositionUpdate() {
        guard !positionUpdatePending else { return }
        positionUpdatePending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.positionUpdatePending = false
            guard !self.updating, !self.scrollMotion.isAnimating else { return }
            if self.resizeAnchorExpiry == nil, !self.followsLatest {
                self.resizeAnchor = FeedTextScrollAnchor(document: self.transcript, viewport: self.scroll.documentVisibleRect)
            }
            if self.resizeAnchorExpiry == nil || self.transcript.selectedRange().length == 0 {
                self.renderEarlierIfNearTop()
            }
            if self.transcript.bounds.height > self.scroll.contentSize.height + 2,
               self.scroll.documentVisibleRect.maxY < self.transcript.bounds.maxY - 8 {
                self.pauseFollowing()
            }
        }
    }

    /// Typeset the messages just before the first one shown, leaving what is
    /// on screen exactly where it is.
    private func renderEarlier(_ count: Int? = nil) {
        guard firstRendered > 0, let storage = transcript.textStorage else { return }
        let from = count.map { max(0, firstRendered - $0) } ?? Self.pageStart(feed.records, before: firstRendered)
        guard from < firstRendered else { return }
        let earlier = NSMutableAttributedString(string: "")
        var offsets: [Int] = []
        for record in feed.records[from..<firstRendered] {
            offsets.append(earlier.length)
            earlier.append(render(record))
        }
        let wasUpdating = updating
        updating = true
        textAnimator?.stop(); textAnimator = nil
        resizeAnchor = nil
        let height = transcript.frame.height, y = scroll.contentView.bounds.origin.y
        storage.beginEditing()
        storage.insert(earlier, at: 0)
        storage.endEditing()
        starts = offsets + starts.map { $0 + earlier.length }
        firstRendered = from
        revealState = StreamTextRevealState(text: transcript.string)
        if scroll.contentSize.width >= 1 {
            sizeTranscript()
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y + transcript.frame.height - height))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        updating = wasUpdating
    }

    /// Keep a screenful typeset above the reader, so scrolling up never meets a blank.
    private func renderEarlierIfNearTop() {
        guard firstRendered > 0, scroll.contentSize.width >= 1 else { return }
        var rounds = 0
        while firstRendered > 0, rounds < 8, scroll.documentVisibleRect.minY < max(600, scroll.contentSize.height) {
            renderEarlier(); rounds += 1
        }
    }
    private func pauseFollowing() { scrollMotion.cancel(); followsLatest = false; latest.isHidden = false }
    private func sizeTranscript() {
        guard let layout = transcript.layoutManager as? ConversationLayoutManager,
              let container = transcript.textContainer, let storage = transcript.textStorage else { return }
        layout.ensureLayout(for: container)
        transcript.sizeToFit()
        // The spacer paragraphs separate turns, but their final empty line is
        // not part of the conversation's bottom margin. Match the margin above
        // the first surface instead, keeping the latest reply clear of the edge.
        var first: NSRect?
        var last: NSRect?
        let all = NSRange(location: 0, length: storage.length)
        storage.enumerateAttribute(.conversationBubble, in: all) { value, range, stop in
            guard value is ConversationBubble else { return }
            first = layout.bubbleRect(forCharacterRange: range, in: container); stop.pointee = true
        }
        storage.enumerateAttribute(.conversationBubble, in: all, options: .reverse) { value, range, stop in
            guard value is ConversationBubble else { return }
            last = layout.bubbleRect(forCharacterRange: range, in: container); stop.pointee = true
        }
        if let first, let last {
            let margin = transcript.textContainerOrigin.y + first.minY
            let height = ceil(transcript.textContainerOrigin.y + last.maxY + margin)
            transcript.setFrameSize(NSSize(width: transcript.frame.width, height: max(scroll.contentSize.height, height)))
        }
    }
    /// Only the pane submitting a message resumes; other views keep their place.
    func resumeLiveActivity(animated: Bool = false) {
        followsLatest = true; latest.isHidden = true
        transcript.setSelectedRange(NSRange(location: transcript.string.utf16.count, length: 0))
        scrollToLatest(animated: animated)
    }
    @objc private func showLatest() { resumeLiveActivity() }
    private func scrollToLatest(animated: Bool = true) {
        let y = max(0, transcript.bounds.height - scroll.contentSize.height)
        scrollMotion.move(to: y, animated: animated)
    }
    override func layout() {
        super.layout()
        let viewportSize = scroll.contentSize
        guard viewportSize != lastViewportSize else { return }
        lastViewportSize = viewportSize
        // No width yet: there is nothing to wrap the transcript to.
        guard viewportSize.width >= 1 else { return }
        updating = true
        scrollMotion.cancel()
        sizeTranscript()
        if followsLatest, transcript.selectedRange().length == 0 {
            scrollToLatest(animated: false)
            resizeAnchor = nil
        } else if let y = resizeAnchor?.position(in: transcript) {
            let limit = max(0, transcript.bounds.height - viewportSize.height)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: min(limit, max(0, y))))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        // Prepending text while rewrapping changes a selection's character
        // offsets. Wait for an actual upward scroll to extend the transcript.
        if transcript.selectedRange().length == 0 { renderEarlierIfNearTop() }
        resizeAnchorExpiry?.cancel()
        let expiry = DispatchWorkItem { [weak self] in self?.resizeAnchorExpiry = nil }
        resizeAnchorExpiry = expiry
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: expiry)
        updating = false
    }
}

/// The transcript's text view. Select All reaches the whole conversation,
/// including messages that have not been typeset yet.
@MainActor
final class ConversationTranscriptView: NSTextView {
    var onSelectAll: (() -> Void)?
    var onOpenImage: ((ConversationImageCell) -> Void)?
    override func keyDown(with event: NSEvent) {
        let range = selectedRange()
        if [36, 49, 76].contains(event.keyCode), event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
           let storage = textStorage, range.length <= 1, range.location < storage.length,
           let attachment = storage.attribute(.attachment, at: range.location, effectiveRange: nil) as? NSTextAttachment,
           let cell = attachment.attachmentCell as? ConversationImageCell {
            onOpenImage?(cell)
            return
        }
        super.keyDown(with: event)
    }
    override func selectAll(_ sender: Any?) {
        onSelectAll?()
        super.selectAll(sender)
    }
}

/// A compact activity line above the composer. The quiet dot rhythm signals
/// ongoing work; the activity and tabular timer remain readable without motion.
@MainActor
final class ConversationWorkingIndicator: NSView {
    static let height: CGFloat = 24
    static let bottomMargin: CGFloat = 8
    var detail: (() -> String?)?
    var onFinished: (() -> Void)?
    private let signal = NSView()
    private let label = NSTextField(labelWithString: "Working")
    private let elapsed = NSTextField(labelWithString: "")
    private var dots: [CALayer] = []
    private var timer: Timer?
    private var startedAt: Date?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        signal.wantsLayer = true
        label.font = .systemFont(ofSize: Typography.caption.pointSize, weight: .medium)
        label.textColor = FeedPalette.text
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        elapsed.font = Typography.counter; elapsed.textColor = FeedPalette.muted
        elapsed.setContentCompressionResistancePriority(.required, for: .horizontal)
        elapsed.isHidden = true
        for index in 0..<3 {
            let dot = CALayer()
            dot.bounds = CGRect(x: 0, y: 0, width: 4, height: 4); dot.cornerRadius = 2
            dot.position = CGPoint(x: 3 + CGFloat(index) * 7, y: Self.height / 2)
            dot.opacity = 0.75
            signal.layer?.addSublayer(dot); dots.append(dot)
        }
        let row = NSStackView(views: [signal, label, elapsed])
        row.orientation = .horizontal; row.alignment = .centerY; row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor), row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor), row.bottomAnchor.constraint(equalTo: bottomAnchor),
            signal.widthAnchor.constraint(equalToConstant: 22), signal.heightAnchor.constraint(equalToConstant: Self.height)
        ])
        for child in [signal, label, elapsed, row] { child.setAccessibilityElement(false) }
        setAccessibilityElement(true); setAccessibilityRole(.staticText)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(displayOptionsChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        updateColors()
    }
    required init?(coder: NSCoder) { fatalError("Not implemented") }
    deinit {
        timer?.invalidate()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    var text: String { label.stringValue + (elapsed.isHidden ? "" : " " + elapsed.stringValue) }

    /// Names the latest activity in plain words; the stream shows the details.
    nonisolated static func activity(after records: [StreamRecord]) -> String {
        guard let last = records.last(where: { $0.kind != StreamKind.system.rawValue }) else { return "Working" }
        switch StreamKind(rawValue: last.kind) {
        case .user: return "Thinking"
        case .reasoning: return "Thinking"
        case .command: return last.command?.state == .running ? "Running a command" : "Working"
        case .output: return "Reading command output"
        case .change: return "Editing files"
        case .code: return "Writing code"
        case .tool: return "Using a tool"
        case .prose: return "Writing"
        case .compaction: return "Compacting context"
        default: return "Working"
        }
    }

    func start() {
        startedAt = Date()
        refresh(); animate()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }
    func stop() {
        timer?.invalidate(); timer = nil; startedAt = nil
        dots.forEach { $0.removeAllAnimations() }
    }
    func refresh() {
        guard let activity = detail?() else {
            if timer != nil { onFinished?() }
            return
        }
        label.stringValue = activity
        var duration = ""
        if let startedAt {
            let seconds = Int(Date().timeIntervalSince(startedAt))
            if seconds > 0 { duration = seconds < 60 ? "\(seconds)s" : "\(seconds / 60)m \(seconds % 60)s" }
        }
        elapsed.stringValue = duration.isEmpty ? "" : "· " + duration
        elapsed.isHidden = duration.isEmpty
        setAccessibilityLabel("Agent is working: " + text)
    }
    @objc private func displayOptionsChanged() {
        if timer != nil { animate() }
    }
    private func animate() {
        dots.forEach { $0.removeAllAnimations() }
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let now = CACurrentMediaTime()
        for (index, dot) in dots.enumerated() {
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 0.3; pulse.toValue = 1
            pulse.duration = 0.45; pulse.autoreverses = true; pulse.repeatCount = .infinity
            pulse.beginTime = now + Double(index) * 0.18
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            dot.add(pulse, forKey: "pulse")
        }
    }
    fileprivate func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            dots.forEach { $0.backgroundColor = FeedPalette.blue.cgColor }
        }
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateColors() }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Core Animation drops animations when a layer leaves its window.
        if window != nil, timer != nil { animate() }
    }
}
