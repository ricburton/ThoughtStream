import AppKit

/// Keep semantic category colors on the canvas they were designed for. A neutral
/// selection fill underneath their translucent tints loses contrast in both
/// appearances; an outline gives selection a stable, separate cue.
@MainActor
final class FeedOverviewRow: NSTableRowView {
    /// Corner radius of the row's outer edge. The overview clips its scrolling
    /// content to the same radius: a rounder mask cuts the selection outline
    /// off the first and last rows.
    static let cornerRadius: CGFloat = 8
    private static let outlineInset: CGFloat = 1
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
    override func drawSelection(in dirtyRect: NSRect) {
        guard isSelected else { return }
        FeedPalette.blue.setStroke()
        let radius = Self.cornerRadius - Self.outlineInset
        let outline = NSBezierPath(roundedRect: bounds.insetBy(dx: Self.outlineInset, dy: Self.outlineInset), xRadius: radius, yRadius: radius)
        outline.lineWidth = 1.5
        outline.stroke()
    }
}

/// Shared measurement keeps the table's height and the cell's text frames in
/// agreement as the overview narrows. No space is reserved for hidden metadata.
@MainActor
struct FeedOverviewLayout {
    static let inset: CGFloat = 12
    let category: NSRect
    let name: NSRect
    let detail: NSRect
    let elapsed: NSRect
    let height: CGFloat

    static func nameFont(for entry: FeedHighlight) -> NSFont {
        let font = entry.prominence == .reasoning && !entry.showsOverviewBadge
            ? Typography.metadata : entry.prominence == .created ? Typography.section : Typography.caption
        return font
    }
    static func detailFont(for entry: FeedHighlight) -> NSFont {
        entry.prominence == .reasoning ? Typography.caption : Typography.metadata
    }
    static func detailLines(for entry: FeedHighlight) -> Int {
        switch entry.prominence {
        case .reasoning, .error: return 3
        case .created, .response: return 2
        case .activity: return 1
        }
    }
    init(entry: FeedHighlight, width: CGFloat) {
        let textWidth = max(1, width - Self.inset * 2)
        var y = Self.inset
        func textFrame(_ text: String, font: NSFont, lines: Int = 1) -> NSRect {
            guard !text.isEmpty else { return .zero }
            let lineHeight = ceil(font.pointSize * 1.4)
            let preview = String(text.prefix(max(256, Int(textWidth) * lines)))
            let measured = Typography.wrappingText(preview, font: font, color: .labelColor)
                .boundingRect(with: NSSize(width: max(1, textWidth - 4), height: CGFloat(lines) * lineHeight),
                              options: [.usesLineFragmentOrigin, .usesFontLeading]).height
            let height = min(CGFloat(lines) * lineHeight, max(lineHeight, ceil(measured)))
            let frame = NSRect(x: Self.inset, y: y, width: textWidth, height: height)
            y += height + 6
            return frame
        }
        category = textFrame(entry.showsOverviewBadge ? entry.overviewBadge : "",
                             font: InterfaceTypography.font(Typography.badge))
        name = textFrame(entry.title, font: InterfaceTypography.font(Self.nameFont(for: entry)))
        detail = textFrame(entry.overviewPreview, font: InterfaceTypography.font(Self.detailFont(for: entry)), lines: Self.detailLines(for: entry))
        // A separate status line leaves room for long durations at narrow widths.
        elapsed = textFrame(entry.command == nil ? "" : "Status", font: InterfaceTypography.font(Typography.timestamp))
        height = y - 6 + Self.inset
    }
}

@MainActor
final class FeedOverviewCell: NSView {
    private var entry: FeedHighlight
    private let category = NSTextField(labelWithString: "")
    private let name = NSTextField(labelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let elapsed = NSTextField(labelWithString: "")
    override var isFlipped: Bool { true }

    static func height(for entry: FeedHighlight, width: CGFloat) -> CGFloat {
        FeedOverviewLayout(entry: entry, width: width).height
    }

    init(entry: FeedHighlight) {
        self.entry = entry
        super.init(frame: .zero)
        let ink = entry.prominence == .error ? FeedPalette.red
            : entry.prominence == .reasoning ? FeedPalette.purple
            : entry.prominence == .created ? FeedPalette.green : FeedPalette.muted
        category.stringValue = entry.overviewBadge
        category.font = Typography.badge
        category.textColor = ink
        category.isHidden = !entry.showsOverviewBadge
        category.setAccessibilityIdentifier("overview-category")
        name.stringValue = entry.title
        name.font = FeedOverviewLayout.nameFont(for: entry)
        name.textColor = entry.prominence == .error || (entry.prominence == .reasoning && !entry.showsOverviewBadge) ? ink
            : entry.prominence == .activity ? FeedPalette.muted : FeedPalette.text
        name.maximumNumberOfLines = 1
        name.lineBreakMode = entry.kind == "Changes" ? .byTruncatingMiddle : .byTruncatingTail
        detail.font = FeedOverviewLayout.detailFont(for: entry)
        detail.textColor = entry.prominence == .reasoning ? FeedPalette.text : FeedPalette.muted
        detail.attributedStringValue = Typography.wrappingText(entry.overviewPreview, font: detail.font!, color: detail.textColor!)
        detail.maximumNumberOfLines = FeedOverviewLayout.detailLines(for: entry)
        detail.lineBreakMode = .byTruncatingTail
        detail.cell?.truncatesLastVisibleLine = true
        elapsed.font = Typography.timestamp
        elapsed.textColor = FeedPalette.muted
        elapsed.lineBreakMode = .byTruncatingTail
        elapsed.isHidden = entry.command == nil
        for child in [category, name, detail, elapsed] { addSubview(child) }
        updateClock()
        setAccessibilityLabel(entry.overviewAccessibilityLabel)
    }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); InterfaceTypography.apply(to: self) }
    override func layout() {
        super.layout()
        let geometry = FeedOverviewLayout(entry: entry, width: bounds.width)
        category.frame = geometry.category
        name.frame = geometry.name
        detail.frame = geometry.detail
        elapsed.frame = geometry.elapsed
    }

    required init?(coder: NSCoder) { fatalError("Not implemented") }
    override func draw(_ dirtyRect: NSRect) {
        guard entry.prominence == .created || entry.prominence == .reasoning else { return }
        let accent = entry.prominence == .reasoning ? FeedPalette.purple : FeedPalette.green
        accent.withAlphaComponent(0.04).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 6, yRadius: 6).fill()
    }
    /// Text updates keep the card and selection in place. A visual category or
    /// command-state change needs a different set of labels.
    func update(_ value: FeedHighlight) -> Bool {
        guard entry.prominence == value.prominence, entry.overviewBadge == value.overviewBadge,
              entry.showsOverviewBadge == value.showsOverviewBadge,
              entry.command?.state == value.command?.state else { return false }
        entry = value
        name.stringValue = value.title
        if detail.stringValue != value.overviewPreview {
            detail.attributedStringValue = Typography.wrappingText(value.overviewPreview, font: detail.font!, color: detail.textColor!)
        }
        setAccessibilityLabel(value.overviewAccessibilityLabel)
        updateClock()
        needsLayout = true
        return true
    }
    func updateClock() {
        if let activity = entry.command {
            let duration = activity.state == .unknown ? "Unknown" : activity.elapsed()
            let outcome = activity.state == .running ? "Running" : activity.state == .succeeded ? "Succeeded" : activity.state == .failed ? "Failed" : activity.state == .interrupted ? "Interrupted" : "Status unavailable"
            let symbol = activity.state == .running ? "Running ·" : activity.state == .succeeded ? "✓" : activity.state == .failed ? "×" : activity.state == .interrupted ? "■" : "?"
            elapsed.stringValue = "\(symbol)  \(duration)"
            elapsed.textColor = activity.state == .failed ? FeedPalette.red : FeedPalette.muted
            let exit = activity.exitCode.map { " · exit \($0)" } ?? ""
            elapsed.setAccessibilityLabel("\(outcome), \(duration)\(exit)")
            let status = entry.title.caseInsensitiveCompare(outcome) == .orderedSame ? entry.title : "\(entry.title) · \(outcome)"
            toolTip = ["\(status) · \(duration)\(exit)", entry.overviewDetail]
                .filter { !$0.isEmpty }.joined(separator: "\n")
        } else {
            toolTip = [entry.overviewAccessibilityLabel, entry.overviewDetail].filter { !$0.isEmpty }.joined(separator: "\n")
        }
    }
}
