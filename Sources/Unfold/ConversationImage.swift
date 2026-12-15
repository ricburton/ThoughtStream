import AppKit

/// TextKit asks the cell for its size again when a pane rewraps. The preview
/// occupies one character throughout loading, resizing and selection.
final class ConversationImageCell: NSTextAttachmentCell {
    let reference: NativeImageReference
    let isUser: Bool
    let isLoading: Bool
    private let preferredSize: NSSize
    private let original: URL?

    @MainActor
    init(reference: NativeImageReference, isUser: Bool, preview: NSImage?, isLoading: Bool) {
        self.reference = reference
        self.isUser = isUser
        self.isLoading = isLoading
        original = preview == nil && !isLoading ? reference.originalURL(in: nil) : nil
        if let size = preview?.size, size.width > 0, size.height > 0 {
            let scale = min(1, 480 / size.width, 320 / size.height)
            preferredSize = NSSize(width: size.width * scale, height: size.height * scale)
        } else {
            preferredSize = NSSize(width: 164, height: 24)
        }
        super.init(textCell: "")
        image = preview
        setAccessibilityLabel(descriptionForUser)
    }
    required init(coder: NSCoder) { fatalError("Not implemented") }

    @MainActor var label: String {
        if isLoading { return "Loading image…" }
        if let original, !original.isFileURL { return "Open in browser" }
        return image == nil ? "Image unavailable" : "Open \(reference.displayTitle)"
    }
    @MainActor var descriptionForUser: String {
        if original != nil { return "Open original image · \(reference.displayTitle)" }
        if image == nil, reference.displayTitle != "Image" { return "\(label) · \(reference.displayTitle)" }
        return label
    }

    @MainActor func makeAttachment() -> NSTextAttachment {
        // Setting NSTextAttachment.image bypasses this cell and draws the
        // original pixels outside the conversation bubble.
        let attachment = NSTextAttachment()
        attachment.attachmentCell = self
        return attachment
    }

    override func cellSize() -> NSSize { preferredSize }
    override func cellFrame(for textContainer: NSTextContainer, proposedLineFragment lineFrag: NSRect,
                            glyphPosition position: NSPoint, characterIndex charIndex: Int) -> NSRect {
        let width = min(preferredSize.width, max(1, lineFrag.width))
        let height = image == nil ? preferredSize.height : preferredSize.height * width / preferredSize.width
        return NSRect(x: 0, y: 0, width: width, height: max(1, height))
    }

    override func draw(withFrame frame: NSRect, in controlView: NSView?) {
        if let image {
            NSGraphicsContext.saveGraphicsState()
            let radius = min(10, min(frame.width, frame.height) / 6)
            NSBezierPath(roundedRect: frame, xRadius: radius, yRadius: radius).addClip()
            image.draw(in: frame, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
            NSGraphicsContext.restoreGraphicsState()
        } else {
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            let text = NSAttributedString(string: label, attributes: [
                .font: Typography.interface, .foregroundColor: isUser ? NSColor.white : original == nil ? FeedPalette.muted : FeedPalette.blue,
                .underlineStyle: original == nil ? 0 : NSUnderlineStyle.single.rawValue, .paragraphStyle: style
            ])
            let height = text.size().height
            text.draw(in: NSRect(x: frame.minX, y: frame.midY - height / 2, width: frame.width, height: height))
        }
    }
}

/// A small per-conversation cache keeps streaming updates from reloading the
/// same image. A task never retains the view or writes into a different chat.
@MainActor
final class ConversationImages {
    private let previews = NSCache<NSString, NSImage>()
    private var pending: [String: Task<Void, Never>] = [:]
    private var failed = Set<String>()
    var project: URL? {
        didSet { if project != oldValue { reset() } }
    }
    var onLoad: ((String, NSImage?) -> Void)?

    init() { previews.totalCostLimit = 32 * 1024 * 1024 }
    deinit { pending.values.forEach { $0.cancel() } }

    func reset() {
        pending.values.forEach { $0.cancel() }
        pending.removeAll(); failed.removeAll(); previews.removeAllObjects()
    }

    /// A click can beat the first thumbnail decode. Share the existing load.
    func preview(for source: String) async -> NSImage? {
        await pending[source]?.value
        return previews.object(forKey: source as NSString)
    }

    func cell(for reference: NativeImageReference, isUser: Bool) -> ConversationImageCell {
        let key = reference.source
        let preview = previews.object(forKey: key as NSString)
        let loading = preview == nil && !failed.contains(key)
        if loading, pending[key] == nil {
            pending[key] = Task { [weak self, project] in
                let bitmap = try? await NativeImageStore.shared.preview(for: reference, project: project)
                guard let self, !Task.isCancelled else { return }
                self.pending[key] = nil
                let image = bitmap.map { NSImage(cgImage: $0, size: .zero) }
                if let image, let bitmap {
                    self.previews.setObject(image, forKey: key as NSString, cost: bitmap.bytesPerRow * bitmap.height)
                } else { self.failed.insert(key) }
                self.onLoad?(key, image)
            }
        }
        return ConversationImageCell(reference: reference, isUser: isUser, preview: preview, isLoading: loading)
    }
}
