import AppKit

/// The composer's primary action, with a quieter surface and a separate Return hint.
@MainActor
final class ComposerSendButton: NSButton {
    private var hoverArea: NSTrackingArea?
    private var hovering = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        setButtonType(.momentaryPushIn)
        font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        setContentHuggingPriority(.required, for: .horizontal)
        // Drop the Return hint before AppKit widens the pane to fit the button.
        setContentCompressionResistancePriority(.dragThatCannotResizeWindow, for: .horizontal)
        setAccessibilityHelp("Enter to send or steer. Shift Enter inserts a new line.")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var title: String {
        didSet { needsDisplay = true }
    }
    override var font: NSFont? {
        didSet { invalidateIntrinsicContentSize(); needsDisplay = true }
    }
    override var isEnabled: Bool {
        didSet { needsDisplay = true }
    }
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }

    private var labelFont: NSFont {
        InterfaceTypography.font(.systemFont(ofSize: font?.pointSize ?? 13, weight: .semibold))
    }

    override var intrinsicContentSize: NSSize {
        // Reserve the longer action so starting a turn does not move the controls.
        let labelWidth = ["Send", "Steer"].map {
            ceil(($0 as NSString).size(withAttributes: [.font: labelFont]).width)
        }.max() ?? 0
        return NSSize(width: 13 + labelWidth + 10 + 20 + 7, height: 28)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override var focusRingMaskBounds: NSRect { bounds.insetBy(dx: 1, dy: 1) }
    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: focusRingMaskBounds, xRadius: 8, yRadius: 8).fill()
    }

    override func draw(_ dirtyRect: NSRect) {
        let pressed = isEnabled && isHighlighted
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        if pressed && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let transform = AffineTransform(translationByX: bounds.midX, byY: bounds.midY)
            var scale = transform
            scale.scale(0.96)
            scale.translate(x: -bounds.midX, y: -bounds.midY)
            (scale as NSAffineTransform).concat()
        }

        let rect = bounds.insetBy(dx: 1, dy: 1)
        let shape = NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8)
        let base = isEnabled ? FeedPalette.outgoingMessage : FeedPalette.selection
        let fill = pressed ? base.blended(withFraction: 0.14, of: .black) ?? base
            : hovering && isEnabled ? base.blended(withFraction: 0.08, of: .white) ?? base : base

        if isEnabled && !pressed {
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.12)
            shadow.shadowBlurRadius = 2
            shadow.shadowOffset = NSSize(width: 0, height: -1)
            shadow.set()
            fill.setFill(); shape.fill()
            NSGraphicsContext.restoreGraphicsState()
        }
        let top = fill.blended(withFraction: isEnabled ? 0.04 : 0, of: .white) ?? fill
        NSGradient(starting: top, ending: fill)?.draw(in: shape, angle: isFlipped ? 90 : -90)

        if NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast {
            FeedPalette.text.setStroke(); shape.lineWidth = 1; shape.stroke()
        }

        let ink = isEnabled ? NSColor.white : FeedPalette.muted
        // Keep the action readable when a narrow pane cannot fit its Return hint.
        let showsReturnHint = bounds.width >= intrinsicContentSize.width - 0.5
        let badgeRect = NSRect(x: rect.maxX - 26, y: rect.midY - 9, width: 20, height: 18)
        if showsReturnHint {
            let badge = NSBezierPath(roundedRect: badgeRect, xRadius: 4, yRadius: 4)
            ink.withAlphaComponent(isEnabled ? 0.1 : 0.08).setFill(); badge.fill()
        }

        let label = NSAttributedString(string: title, attributes: [.font: labelFont, .foregroundColor: ink])
        let labelArea = showsReturnHint
            ? NSRect(x: rect.minX + 12, y: rect.minY,
                     width: badgeRect.minX - 10 - (rect.minX + 12), height: rect.height)
            : rect.insetBy(dx: 8, dy: 0)
        label.draw(at: NSPoint(x: labelArea.midX - label.size().width / 2,
                              y: rect.midY - label.size().height / 2))

        guard showsReturnHint else { return }
        let symbol = NSImage(systemSymbolName: "return", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))?
            .withSymbolConfiguration(.init(paletteColors: [ink.withAlphaComponent(0.8)]))
        if let symbol {
            let factor = min(12 / symbol.size.width, 11 / symbol.size.height)
            let size = NSSize(width: symbol.size.width * factor, height: symbol.size.height * factor)
            symbol.draw(in: NSRect(x: badgeRect.midX - size.width / 2,
                                  y: badgeRect.midY - size.height / 2,
                                  width: size.width, height: size.height))
        }
    }
}
