import AppKit

/// How much of a chat pane the readable conversation occupies. Dragging the
/// divider in any pane updates that pane and becomes the default for new ones.
enum ConversationSplit {
    static let defaultFraction: CGFloat = 0.25
    static let minimumFraction: CGFloat = 0.04
    // The endpoint means logs are fully collapsed, including after a resize.
    static let maximumFraction: CGFloat = 1
    static let minimumHeight: CGFloat = 56
    static let minimumStreamHeight: CGFloat = 80
    static let defaultsKey = "conversationPaneFraction"

    static func clamp(_ fraction: CGFloat) -> CGFloat {
        guard fraction.isFinite else { return defaultFraction }
        return min(maximumFraction, max(minimumFraction, fraction))
    }

    static func stored(in defaults: UserDefaults = .standard) -> CGFloat {
        guard let value = defaults.object(forKey: defaultsKey) as? Double else { return defaultFraction }
        return clamp(CGFloat(value))
    }

    static func store(_ fraction: CGFloat, in defaults: UserDefaults = .standard) {
        defaults.set(Double(clamp(fraction)), forKey: defaultsKey)
    }
}

/// A full-width grab strip over the divider between the activity stream
/// and the conversation. Drag up to see more conversation, down to see less;
/// double-click restores the default split.
@MainActor
final class ConversationResizeHandle: NSView {
    static let thickness: CGFloat = 22
    var onBegin: (() -> Void)?
    /// Vertical distance moved since the drag began, in points; upward is positive.
    var onDrag: ((CGFloat) -> Void)?
    var onEnd: (() -> Void)?
    var onReset: (() -> Void)?
    private var startY: CGFloat? { didSet { updateEmphasis() } }
    private var hovering = false { didSet { updateEmphasis() } }
    private var hoverArea: NSTrackingArea?
    /// 0 at rest, 1 under the pointer or while dragging. Animated, so the grip
    /// warms and settles instead of switching.
    @objc dynamic var emphasis: CGFloat = 0 { didSet { needsDisplay = true } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(true)
        setAccessibilityRole(.splitter)
        setAccessibilityLabel("Resize conversation")
        toolTip = "Drag up to hide logs, down to reveal them · double-click to reset"
    }
    required init?(coder: NSCoder) { fatalError("Not implemented") }

    override class func defaultAnimation(forKey key: NSAnimatablePropertyKey) -> Any? {
        key == "emphasis" ? CABasicAnimation() : super.defaultAnimation(forKey: key)
    }
    private func updateEmphasis() {
        let target: CGFloat = hovering || startY != nil ? 1 : 0
        guard target != emphasis else { return }
        guard window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { emphasis = target; return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = target == 1 ? 0.12 : 0.24
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().emphasis = target
        }
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeUpDown) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area); hoverArea = area
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { if startY == nil { hovering = false } }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount >= 2 { startY = nil; onReset?(); return }
        startY = event.locationInWindow.y
        onBegin?()
    }
    override func mouseDragged(with event: NSEvent) {
        guard let startY else { return }
        onDrag?(event.locationInWindow.y - startY)
    }
    override func mouseUp(with event: NSEvent) {
        guard startY != nil else { return }
        startY = nil
        hovering = bounds.contains(convert(event.locationInWindow, from: nil))
        onEnd?()
    }

    override func draw(_ dirtyRect: NSRect) {
        let active = emphasis > 0.5
        if InterfaceStyle.isBreathe {
            let accent = FeedPalette.blue
            // The hairline warms outward from the grip, fading before the pane's edges.
            if emphasis > 0 {
                NSGradient(colors: [accent.withAlphaComponent(0), accent.withAlphaComponent(0.6 * emphasis), accent.withAlphaComponent(0)],
                           atLocations: [0.04, 0.5, 0.96], colorSpace: .sRGB)?
                    .draw(in: NSRect(x: 0, y: bounds.midY - 0.5, width: bounds.width, height: 1), angle: 0)
            }
            // A slim grabber resting in a break in the line. It widens and takes
            // the accent under the pointer.
            let size = NSSize(width: 36 + 8 * emphasis, height: 5)
            let grip = NSRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
            FeedPalette.canvas.setFill()
            grip.insetBy(dx: -8, dy: -2).fill()
            let rest = FeedPalette.muted.withAlphaComponent(0.3)
            let warm = accent.usingColorSpace(.sRGB).flatMap { rest.usingColorSpace(.sRGB)?.blended(withFraction: emphasis, of: $0) }
            (warm ?? (active ? accent : rest)).setFill()
            NSBezierPath(roundedRect: grip, xRadius: size.height / 2, yRadius: size.height / 2).fill()
            return
        }
        let pill = NSBezierPath(roundedRect: NSRect(x: bounds.midX - 27, y: bounds.midY - 7, width: 54, height: 14),
                                xRadius: 7, yRadius: 7)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(active ? 0.18 : 0.12)
        shadow.shadowBlurRadius = 3
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.set()
        FeedPalette.input.setFill(); pill.fill()
        NSGraphicsContext.restoreGraphicsState()
        (active ? NSColor.secondaryLabelColor : FeedPalette.line).setStroke()
        pill.lineWidth = 1; pill.stroke()
        NSColor.secondaryLabelColor.withAlphaComponent(active ? 1 : 0.75).setFill()
        for offset: CGFloat in [-2, 2] {
            NSBezierPath(roundedRect: NSRect(x: bounds.midX - 12, y: bounds.midY + offset - 0.75, width: 24, height: 1.5),
                         xRadius: 0.75, yRadius: 0.75).fill()
        }
    }
}

/// Softens an edge that scrolling content passes beneath: rows dissolve into
/// the pane instead of being cut by the divider or a heading. Never takes clicks.
@MainActor
final class ConversationEdgeFade: NSView {
    /// The side where the content has fully dissolved.
    enum Edge { case top, bottom }
    static let height: CGFloat = 16
    private let edge: Edge

    init(edge: Edge) {
        self.edge = edge
        super.init(frame: .zero)
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError("Not implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        // Matrix keeps its rain visible through the feed.
        guard !InterfaceStyle.isMatrix else { return }
        let canvas = FeedPalette.canvas
        NSGradient(colors: [canvas, canvas.withAlphaComponent(0.5), canvas.withAlphaComponent(0)],
                   atLocations: [0, 0.4, 1], colorSpace: .sRGB)?.draw(in: bounds, angle: edge == .bottom ? 90 : 270)
    }
}
