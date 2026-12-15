import AppKit

/// The pane dividers keep their native appearance and accessibility, but a drag
/// is tracked in the whole row/column's coordinates, not a moving nested pair.
@MainActor
private final class PaneSplitView: NSSplitView {
    var positionRequested: ((Int, CGFloat) -> Void)?
    var beginDrag: ((Int, NSPoint) -> ((NSPoint) -> Void)?)?

    override var dividerColor: NSColor {
        InterfaceStyle.hasRoundedPanes ? FeedPalette.backdrop : super.dividerColor
    }
    /// Between cards the divider is only a gap: paint it as the backdrop in
    /// both appearances rather than as AppKit's dark hairline.
    override func drawDivider(in rect: NSRect) {
        guard InterfaceStyle.hasRoundedPanes else { super.drawDivider(in: rect); return }
        FeedPalette.backdrop.setFill(); rect.fill()
    }
    private func dividerHitRect(after pane: NSView) -> NSRect {
        if isVertical {
            return NSRect(x: pane.frame.maxX - 3, y: 0, width: dividerThickness + 6, height: bounds.height)
        }
        let y = isFlipped ? pane.frame.maxY : pane.frame.minY - dividerThickness
        return NSRect(x: 0, y: y - 3, width: bounds.width, height: dividerThickness + 6)
    }
    private func dividerIndex(at point: NSPoint) -> Int? {
        let panes = arrangedSubviews
        let position = isVertical ? point.x : (isFlipped ? point.y : -point.y)
        var low = 0, high = panes.count - 1
        while low < high {
            let index = low + (high - low) / 2
            let hit = dividerHitRect(after: panes[index])
            if hit.contains(point) { return index }
            let start = isVertical ? hit.minX : (isFlipped ? hit.minY : -hit.maxY)
            if position < start { high = index } else { low = index + 1 }
        }
        return nil
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        if !isHidden, dividerIndex(at: convert(point, from: superview)) != nil { return self }
        return super.hitTest(point)
    }
    override func resetCursorRects() {
        super.resetCursorRects()
        let visible = visibleRect
        for pane in arrangedSubviews.dropLast() {
            let rect = dividerHitRect(after: pane)
            if rect.intersects(visible) {
                addCursorRect(rect, cursor: isVertical ? .resizeLeftRight : .resizeUpDown)
            }
        }
    }
    override func mouseDown(with event: NSEvent) {
        guard let index = dividerIndex(at: convert(event.locationInWindow, from: nil)),
              let window, let update = beginDrag?(index, event.locationInWindow) else {
            super.mouseDown(with: event); return
        }
        var previous = event.locationInWindow
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.locationInWindow != previous { update(next.locationInWindow) }
            previous = next.locationInWindow
            if next.type == .leftMouseUp { break }
        }
    }
    override func resizeSubviews(withOldSize oldSize: NSSize) {
        guard !bounds.isEmpty else { return }
        super.resizeSubviews(withOldSize: oldSize)
    }
    override func setPosition(_ position: CGFloat, ofDividerAt dividerIndex: Int) {
        if let positionRequested {
            positionRequested(dividerIndex, position)
        } else {
            super.setPosition(position, ofDividerAt: dividerIndex)
        }
    }

}

/// Allocate space proportionally, fixing panes at their minimum only as needed.
/// If an external frame change is smaller than all minima, degrade together
/// instead of producing negative sizes or conflicting required constraints.
enum PaneSizing {
    static func shares(total: CGFloat, weights: [CGFloat], minima: [CGFloat]) -> [CGFloat] {
        guard !weights.isEmpty, weights.count == minima.count else { return [] }
        let available = max(0, total)
        let minimum = minima.reduce(0, +)
        if available < minimum {
            return minima.map { minimum > 0 ? available * $0 / minimum : 0 }
        }
        var result = Array(repeating: CGFloat.zero, count: weights.count)
        var pending = Array(weights.indices)
        var remaining = available
        while !pending.isEmpty {
            let weight = pending.reduce(CGFloat.zero) { $0 + max(0.0001, weights[$1]) }
            let fixed = pending.filter { remaining * max(0.0001, weights[$0]) / weight < minima[$0] }
            if fixed.isEmpty {
                for index in pending { result[index] = remaining * max(0.0001, weights[index]) / weight }
                break
            }
            for index in fixed { result[index] = minima[index]; remaining -= minima[index] }
            let fixedIndices = Set(fixed)
            pending.removeAll { fixedIndices.contains($0) }
        }
        return result
    }
}

/// One native split per row or stack, regardless of how the persisted binary
/// tree was grouped. A divider drag then runs one layout pass for the row.
@MainActor
final class PaneLayoutController: NSViewController, NSSplitViewDelegate {
    private let model: PaneLayout
    private var split: PaneSplitView?
    var splitView: NSSplitView? { split }
    private var branches: [PaneLayoutController] = []
    private weak var layoutParent: PaneLayoutController?
    private var laneWeights: [CGFloat]?
    private let resized: () -> Void
    private var arranging = false
    private var lastSize = NSSize.zero
    /// A pane's column joins its host when the host first comes on screen. A
    /// project with dozens of panes then lays out only the few being looked at.
    private(set) var isMounted = false
    /// Panes just outside the viewport can remain attached for a quick
    /// reverse scroll without rewrapping their text on every resize.
    private var needsVisibleFit = false
    /// Root only: nothing is left to mount or fit on scroll.
    private var everyPaneMounted = false
    /// Root only: hold columns back while a caller is still positioning the tree.
    var mountsVisiblePanes = true
    /// Completed arrangements let a canvas growth request detect that its
    /// callback already laid out the tree, without repeating the same work.
    private(set) var layoutRevision: UInt64 = 0
    /// Set on the root by a scrolling pane area: the smallest size for every
    /// pane there. Without it a pane never goes below its comfortable minimum
    /// or its own fitting size.
    var paneMinimum: NSSize?
    /// Explicit divider drags may ask the scrolling canvas for more room.
    var requestCanvasExtent: ((Bool, CGFloat) -> Void)?
    /// Set on the root by a scrolling pane area. A column divider then sizes
    /// one column and the canvas takes exactly the width the columns need.
    var resizeCanvasWidth: ((CGFloat) -> Void)?
    /// The width columns must still cover; zero when they may occupy less.
    var columnFillWidth: (() -> CGFloat)?
    var beginManualResize: (() -> Void)?

    convenience init(layout: PaneLayout, columns: [UUID: ChatColumn], configureHost: (TabSplitHostView, ChatColumn) -> Void,
                     resized: @escaping () -> Void) {
        self.init(layout: layout, columns: columns, root: true, configureHost: configureHost, resized: resized)
    }

    private init(layout: PaneLayout, columns: [UUID: ChatColumn], root: Bool,
                 configureHost: (TabSplitHostView, ChatColumn) -> Void, resized: @escaping () -> Void) {
        model = layout
        self.resized = resized
        super.init(nibName: nil, bundle: nil)
        switch layout {
        case .pane where root:
            // One chat still has a row. Opening a second chat or dismissing
            // it keeps the original editor and transcript in the window.
            buildSplit(vertical: true)
            attach(PaneLayoutController(layout: layout, columns: columns, root: false,
                                        configureHost: configureHost, resized: resized))
        case .pane(let id):
            let host = TabSplitHostView()
            view = host
            guard let column = columns[id] else { return }
            configureHost(host, column)
            column.removeFromParent()
            if column.isViewLoaded { column.view.removeFromSuperview() }
            addChild(column)
            // The split tree owns host geometry. Keep the expensive column's
            // frame independent until that geometry has settled for this pass.
            host.clipsToBounds = true
            host.autoresizesSubviews = false
            host.onLayout = { [weak self] in self?.resizeIfNeeded() }
        case .split(let vertical, _, _, _):
            buildSplit(vertical: vertical)
            layout.forEachLane(vertical: vertical, extent: 0) { child, _ in
                attach(PaneLayoutController(layout: child, columns: columns, root: false,
                                            configureHost: configureHost, resized: resized))
            }
        }
    }
    required init?(coder: NSCoder) { fatalError("Not implemented") }

    /// A split around branches that already exist, for changing the tree in place.
    private init(vertical: Bool, branches existing: [PaneLayoutController], resized: @escaping () -> Void) {
        model = .split(vertical: vertical, fraction: 0.5, first: existing[0].model, second: existing[1].model)
        self.resized = resized
        super.init(nibName: nil, bundle: nil)
        buildSplit(vertical: vertical)
        existing.forEach { attach($0) }
    }

    private func buildSplit(vertical: Bool) {
        let split = PaneSplitView()
        split.isVertical = vertical
        split.dividerStyle = .thin
        split.arrangesAllSubviews = false
        self.split = split
        view = split
        split.delegate = self
        split.positionRequested = { [weak self] index, position in self?.moveDivider(index, to: position) }
        split.beginDrag = { [weak self] index, point in self?.beginDividerDrag(index, at: point) }
    }

    func splitView(_ splitView: NSSplitView, resizeSubviewsWithOldSize oldSize: NSSize) {
        // AppKit also asks while the split is being assembled, before a
        // viewport or a complete set of arranged views exists.
        guard !splitView.bounds.isEmpty, extent > dividers,
              splitView.arrangedSubviews.count == branches.count,
              laneWeights == nil || laneWeights?.count == branches.count else {
            splitView.adjustSubviews()
            return
        }
        layoutTree(size: splitView.bounds.size, recursive: false)
        splitView.needsLayout = true
    }

    private func attach(_ branch: PaneLayoutController, at position: Int? = nil) {
        let index = position ?? branches.count
        branch.layoutParent = self
        branches.insert(branch, at: index)
        insertChild(branch, at: index)
        split?.insertArrangedSubview(branch.view, at: index)
    }

    private func detach(at index: Int) {
        let branch = branches.remove(at: index)
        split?.removeArrangedSubview(branch.view)
        branch.view.removeFromSuperview()
        branch.removeFromParent()
        branch.layoutParent = nil
    }

    private func leaf(_ id: UUID) -> PaneLayoutController? {
        if split == nil {
            if case .pane(let value) = model, value == id { return self }
            return nil
        }
        for branch in branches { if let found = branch.leaf(id) { return found } }
        return nil
    }

    /// Insert without disturbing existing hosts, controllers and dividers.
    func insertPane(_ column: ChatColumn, beside target: UUID, vertical: Bool, leading: Bool,
                    configureHost: (TabSplitHostView, ChatColumn) -> Void) -> Bool {
        guard let existing = leaf(target), existing.layoutParent != nil else { return false }
        let added = PaneLayoutController(layout: .pane(column.columnID), columns: [column.columnID: column], root: false,
                                         configureHost: configureHost, resized: resized)
        return insert(added, beside: existing, vertical: vertical, leading: leading)
    }

    private func insert(_ added: PaneLayoutController, beside existing: PaneLayoutController,
                        vertical: Bool, leading: Bool) -> Bool {
        guard let parent = existing.layoutParent,
              let index = parent.branches.firstIndex(of: existing) else { return false }
        if parent.branches.count == 1, parent.axis != vertical {
            parent.split?.isVertical = vertical
            parent.laneWeights = [1]
        }
        if parent.axis == vertical {
            let slot = leading ? index : index + 1
            if let weight = parent.laneWeights?[index] {
                parent.laneWeights?[index] = weight / 2
                parent.laneWeights?.insert(weight / 2, at: slot)
            }
            parent.attach(added, at: slot)
        } else {
            parent.detach(at: index)
            let node = PaneLayoutController(vertical: vertical, branches: leading ? [added, existing] : [existing, added], resized: resized)
            parent.attach(node, at: index)
        }
        everyPaneMounted = false
        return true
    }

    /// Keep the same hosts even when a drag changes a row into a stack.
    /// Within a row or stack the dragged chat takes its width or height along.
    func movePane(_ id: UUID, beside target: UUID, vertical: Bool, leading: Bool) -> Bool {
        guard id != target, let item = leaf(id), let parent = item.layoutParent, let split = parent.split,
              let anchor = leaf(target), let from = parent.branches.firstIndex(of: item) else { return false }
        if parent === self, parent.branches.count == 2, anchor.layoutParent === parent, axis != vertical {
            split.isVertical = vertical
            laneWeights = [1, 1]
        }
        guard parent.axis == vertical, let to = parent.branches.firstIndex(of: anchor) else {
            guard removePane(id) else { return false }
            return insert(item, beside: anchor, vertical: vertical, leading: leading)
        }
        let slot = to + (leading ? 0 : 1) - (from < to ? 1 : 0)
        guard from != slot else { return true }
        if let weight = parent.laneWeights?.remove(at: from) {
            parent.laneWeights?.insert(weight, at: slot)
        }
        // Rearrange the native panes without cycling the text views through
        // viewDidMoveToWindow or resigning the editor's first responder.
        split.removeArrangedSubview(item.view)
        parent.branches.remove(at: from)
        parent.branches.insert(item, at: slot)
        item.removeFromParent()
        parent.insertChild(item, at: slot)
        split.insertArrangedSubview(item.view, at: slot)
        return true
    }

    /// Put a pane's column in its host now, wherever the host is.
    func mountPane(_ id: UUID) {
        guard let pane = root.leaf(id), pane.mount() else { return }
        pane.view.layoutSubtreeIfNeeded()
    }

    /// Give every pane whose host is on screen its column. Returns whether any joined.
    @discardableResult
    func mountVisiblePanes() -> Bool {
        let owner = root
        guard owner.mountsVisiblePanes, !owner.everyPaneMounted else { return false }
        var mounted = false, waiting = false
        func visit(_ node: PaneLayoutController) {
            guard node.split == nil else { node.branches.forEach(visit); return }
            if node.isMounted && !node.needsVisibleFit || !(node.children.first is ChatColumn) { return }
            // Without a clipping ancestor every sized host counts as visible.
            if !node.view.visibleRect.isEmpty { mounted = node.mount() || mounted } else { waiting = true }
        }
        visit(owner)
        owner.everyPaneMounted = !waiting
        return mounted
    }

    /// Keep a margin for reversing a scroll. Beyond it, a previously visited
    /// pane need not participate in window layout until it returns.
    func parkDistantPanes(_ park: (ChatColumn) -> Bool) {
        let visible = view.visibleRect
        guard !visible.isEmpty, view.bounds.width > 2 * visible.width || view.bounds.height > 2 * visible.height else { return }
        let nearby = visible.insetBy(dx: -visible.width / 4, dy: -visible.height / 4)
        func visit(_ node: PaneLayoutController) {
            guard node.split == nil else { node.branches.forEach(visit); return }
            guard node.isMounted, let column = node.children.first as? ChatColumn,
                  !nearby.intersects(view.convert(node.view.bounds, from: node.view)),
                  park(column) else { return }
            column.view.removeFromSuperview()
            node.isMounted = false
            everyPaneMounted = false
        }
        visit(self)
    }

    private func mount() -> Bool {
        guard split == nil, let column = children.first as? ChatColumn else { return false }
        if isMounted {
            guard needsVisibleFit else { return false }
            fitPaneContents(force: true)
            return true
        }
        isMounted = true
        // Give the deferred column a real size before creating its Auto
        // Layout hierarchy so it never tries to render at zero width.
        fitPaneContents(force: true)
        column.view.translatesAutoresizingMaskIntoConstraints = true
        column.view.autoresizingMask = []
        view.addSubview(column.view, positioned: .below, relativeTo: nil)
        return true
    }

    /// Restore measured host widths after insertion, before fitting the canvas.
    /// Vertical stacks share a width; horizontal lanes each keep their own.
    /// Return the required space so the caller can scroll instead of squeezing.
    func preserveWidths(_ widths: [UUID: CGFloat]) -> CGFloat {
        var measured: [ObjectIdentifier: CGFloat] = [:]
        func measure(_ node: PaneLayoutController) -> CGFloat {
            let width: CGFloat
            if let vertical = node.axis {
                let children = node.branches.map(measure)
                width = vertical ? children.reduce(node.dividers, +) : children.max() ?? 0
            } else if case .pane(let id) = node.model {
                width = widths[id] ?? node.view.bounds.width
            } else { width = node.view.bounds.width }
            measured[ObjectIdentifier(node)] = width
            return width
        }
        let required = measure(self)
        func apply(_ node: PaneLayoutController) {
            if node.axis == true {
                node.laneWeights = node.branches.map { measured[ObjectIdentifier($0)]! }
            }
            node.branches.forEach(apply)
        }
        apply(self)
        return required
    }

    /// Remove a lane without rebuilding unrelated rows or detaching their
    /// editors. When a split disappears, merge adjacent runs on the same axis.
    func removePane(_ id: UUID) -> Bool {
        guard let closing = leaf(id), let parent = closing.layoutParent, parent.branches.count > 1,
              let index = parent.branches.firstIndex(of: closing) else { return false }
        if parent.branches.count > 2 {
            parent.detach(at: index)
            parent.laneWeights?.remove(at: index)
            return true
        }
        let survivor = parent.branches[1 - index]
        if parent === self {
            if let vertical = survivor.axis {
                // The surviving row or stack becomes the root. Keep the
                // canvas, its callbacks, and every existing column host.
                let weights = survivor.weights(for: survivor.extent, vertical: vertical)
                parent.detach(at: index)
                parent.detach(at: 0)
                split?.isVertical = vertical
                takeBranches(from: survivor, at: 0)
                laneWeights = weights
            } else {
                parent.detach(at: index)
                parent.laneWeights = [1]
            }
            return true
        }
        guard let grand = parent.layoutParent, let vertical = grand.axis,
              let slot = grand.branches.firstIndex(of: parent) else { return false }
        parent.detach(at: index)
        parent.detach(at: 0)
        if survivor.axis == vertical {
            // Split the old slot's share between its surviving children,
            // allowing for the dividers that now belong to this split.
            var lengths = grand.requestedLengths(vertical: vertical)
            let shares = survivor.requestedLengths(vertical: vertical, extent: lengths[slot])
            lengths.replaceSubrange(slot...slot, with: shares)
            grand.detach(at: slot)
            grand.takeBranches(from: survivor, at: slot)
            grand.laneWeights = lengths
        } else {
            grand.detach(at: slot)
            grand.attach(survivor, at: slot)
        }
        return true
    }

    private func takeBranches(from source: PaneLayoutController, at slot: Int) {
        let children = source.branches
        for index in children.indices.reversed() { source.detach(at: index) }
        for (offset, child) in children.enumerated() { attach(child, at: slot + offset) }
    }

    private var root: PaneLayoutController { layoutParent?.root ?? self }
    private var axis: Bool? { split?.isVertical }
    private var extent: CGFloat {
        guard let split else { return 0 }
        return split.isVertical ? split.bounds.width : split.bounds.height
    }
    private var divider: CGFloat { split?.dividerThickness ?? 1 }
    private var dividers: CGFloat { CGFloat(branches.count - 1) * divider }
    var minimumSize: NSSize {
        minimumSize(paneMinimum: root.paneMinimum)
    }
    func minimumSize(paneMinimum: NSSize?) -> NSSize {
        if let vertical = axis {
            var size = vertical ? NSSize(width: dividers, height: 0) : NSSize(width: 0, height: dividers)
            for branch in branches {
                let child = branch.minimumSize(paneMinimum: paneMinimum)
                if vertical {
                    size.width += child.width
                    size.height = max(size.height, child.height)
                } else {
                    size.height += child.height
                    size.width = max(size.width, child.width)
                }
            }
            return size
        }
        let inset = InterfaceStyle.hasRoundedPanes ? 2 * PaneSurface.inset : 0
        if let minimum = paneMinimum {
            // Panes compact their own chrome and text to fit this floor.
            return NSSize(width: minimum.width + inset, height: minimum.height + inset)
        }
        let column = children.first as? ChatColumn
        let fitting = column?.transcriptDeferred == true && column?.isViewLoaded == false
            ? NSSize.zero : column?.view.fittingSize ?? .zero
        return NSSize(width: max(PaneLayout.minimumPaneSize.width, ceil(fitting.width)) + inset,
                      height: max(PaneLayout.minimumPaneSize.height, ceil(fitting.height)) + inset)
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        resizeIfNeeded()
    }

    private func resizeIfNeeded() {
        guard layoutParent == nil, !arranging, view.bounds.size != lastSize,
              view.bounds.width > 0, view.bounds.height > 0 else { return }
        restoreFractions()
    }

    func applyInterfaceStyle() {
        if split == nil { fitPaneContents() }
        view.needsDisplay = true
        branches.forEach { $0.applyInterfaceStyle() }
    }

    /// Reapply saved lane proportions on every frame change. AppKit's default
    /// nested resizing can otherwise enlarge only one child of each split.
    func restoreFractions() {
        let owner = root
        guard !owner.arranging else { return }
        owner.arranging = true
        // Resize observers can synchronously post another window resize. Keep
        // the guard through that callback, not just through the divider layout.
        defer { owner.arranging = false }
        owner.layoutTree(size: owner.view.bounds.size)
        owner.mountVisiblePanes()
        owner.fitPaneContents()
        owner.view.layoutSubtreeIfNeeded()
        owner.lastSize = owner.view.bounds.size
        owner.layoutRevision &+= 1
        owner.resized()
    }

    private func fitPaneContents(force: Bool = false) {
        if split == nil, let column = children.first as? ChatColumn,
           view.bounds.width > 0, view.bounds.height > 0 {
            if !force, isMounted, !column.isActivePane, !column.transcriptDeferred,
               column.session != nil, view.visibleRect.isEmpty {
                needsVisibleFit = true
                root.everyPaneMounted = false
                return
            }
            needsVisibleFit = false
            let inset = InterfaceStyle.hasRoundedPanes ? PaneSurface.inset : 0
            let frame = NSRect(x: inset, y: inset,
                               width: max(0, view.bounds.width - 2 * inset),
                               height: max(0, view.bounds.height - 2 * inset))
            column.fitInHost(frame, mounted: isMounted)
        }
        branches.forEach { $0.fitPaneContents() }
    }

    /// False until the tree has been laid out for its current size at least once.
    var isArranged: Bool { root.lastSize == root.view.bounds.size && root.lastSize != .zero }

    private func weights(for extent: CGFloat, vertical: Bool) -> [CGFloat] {
        if let laneWeights, laneWeights.count == branches.count { return laneWeights }
        var lengths: [CGFloat] = []
        model.forEachLane(vertical: vertical, extent: extent, divider: divider) { _, length in lengths.append(length) }
        return lengths.count == branches.count ? lengths : Array(repeating: 1, count: branches.count)
    }

    private func layoutTree(size: NSSize, recursive: Bool = true) {
        guard let vertical = axis, !branches.isEmpty else { return }
        let extent = vertical ? size.width : size.height
        let weights = weights(for: extent, vertical: vertical)
        if extent > dividers { laneWeights = weights }
        let minima = branches.map { vertical ? $0.minimumSize.width : $0.minimumSize.height }
        let lengths = PaneSizing.shares(total: extent - dividers, weights: weights, minima: minima)
        // Round cumulative edges, never individual widths. This prevents
        // rounding drift across long rows and keeps the final edge flush.
        let scale = view.window?.backingScaleFactor ?? 1
        func align(_ position: CGFloat) -> CGFloat { (position * scale).rounded() / scale }
        var start: CGFloat = 0
        var changed = false
        for (branch, length) in zip(branches, lengths) {
            let origin = align(start)
            let end = branch === branches.last ? extent : align(start + length)
            let span = max(0, end - origin)
            let frame = vertical ? NSRect(x: origin, y: 0, width: span, height: size.height)
                : NSRect(x: 0, y: view.isFlipped ? origin : size.height - end, width: size.width, height: span)
            if branch.view.frame != frame {
                branch.view.frame = frame
                changed = true
            }
            if recursive, branch.split != nil { branch.layoutTree(size: frame.size) }
            start += length + divider
        }
        if changed {
            view.needsDisplay = true
            view.window?.invalidateCursorRects(for: view)
        }
    }

    private func coordinate(_ windowPoint: NSPoint) -> CGFloat {
        guard let split else { return 0 }
        let point = split.convert(windowPoint, from: nil)
        return split.isVertical ? point.x :
            (split.isFlipped ? point.y : split.bounds.height - point.y)
    }
    private func dividerCoordinate(_ index: Int) -> CGFloat {
        guard let splitView = split else { return 0 }
        let frame = splitView.arrangedSubviews[index].frame
        if splitView.isVertical { return frame.maxX }
        return splitView.isFlipped ? frame.maxY : splitView.bounds.height - frame.minY
    }
    private func beginDividerDrag(_ divider: Int, at point: NSPoint) -> ((NSPoint) -> Void)? {
        guard divider >= 0, divider < branches.count - 1 else { return nil }
        let index = divider + 1
        if axis == true, root.resizeCanvasWidth != nil {
            // Measure from where the drag began so it retraces exactly, and in
            // window coordinates: the canvas can scroll as its width changes.
            let widths = root.paneWidths()
            return { [weak self] current in self?.resizeColumn(at: index, by: current.x - point.x, from: widths) }
        }
        let grabOffset = coordinate(point) - dividerCoordinate(divider)
        return { [weak self] point in
            guard let self else { return }
            self.redistribute(at: index, coordinate: self.coordinate(point) - grabOffset)
        }
    }
    private func moveDivider(_ divider: Int, to position: CGFloat) {
        guard divider >= 0, divider < branches.count - 1 else { return }
        if axis == true, root.resizeCanvasWidth != nil {
            resizeColumn(at: divider + 1, by: position - dividerCoordinate(divider), from: root.paneWidths())
        } else {
            redistribute(at: divider + 1, coordinate: position)
        }
    }

    /// Only the two lanes at the grabbed boundary trade space; a lane at its
    /// minimum passes the remainder to the next one. Every other lane keeps its
    /// size. Matching runs in other rows/columns use the same sizes so a grid
    /// stays aligned while either axis is dragged.
    private func redistribute(at index: Int, coordinate: CGFloat) {
        let owner = root
        guard !owner.arranging, coordinate.isFinite, let vertical = axis else { return }
        let items = branches
        guard index > 0, index < items.count else { return }
        // Measure before the canvas can grow and rescale every lane.
        var lengths = items.map { vertical ? $0.view.bounds.width : $0.view.bounds.height }
        owner.beginManualResize?()
        var minima = items.map { vertical ? $0.minimumSize.width : $0.minimumSize.height }
        let requested = coordinate - CGFloat(index - 1) * divider
        let available = max(0, extent - CGFloat(items.count - 1) * divider)
        let extra = requested + minima.dropFirst(index).reduce(0, +) - available
        if extra > 0, extent > 0, let request = owner.requestCanvasExtent {
            let rootExtent = vertical ? owner.view.bounds.width : owner.view.bounds.height
            request(vertical, rootExtent + extra * rootExtent / extent)
        }
        let total = max(0, extent - CGFloat(items.count - 1) * divider)
        let minimum = minima.reduce(0, +)
        if minimum > total { minima = minima.map { $0 * total / minimum } }
        let low = minima.prefix(index).reduce(0, +)
        let high = total - minima.dropFirst(index).reduce(0, +)
        let before = min(high, max(low, requested))
        let change = before - lengths.prefix(index).reduce(0, +)
        var owed = abs(change)
        lengths[change >= 0 ? index - 1 : index] += owed
        for lane in change >= 0 ? Array(index..<items.count) : Array((0..<index).reversed()) where owed > 0 {
            let given = min(owed, max(0, lengths[lane] - minima[lane]))
            lengths[lane] -= given
            owed -= given
        }
        // Match the axis span, not only the lane count: independent inset groups
        // must not move just because they happen to contain the same number.
        let span = axisSpan(in: owner)
        owner.synchronizeRuns(along: vertical, span: span, weights: lengths, in: owner)
        owner.restoreFractions()
    }

    private func paneWidths() -> [ObjectIdentifier: CGFloat] {
        guard split != nil else { return [ObjectIdentifier(self): view.bounds.width] }
        return branches.reduce(into: [:]) { $0.merge($1.paneWidths()) { first, _ in first } }
    }

    /// A column divider sizes the column before it and nothing else: the
    /// columns after it keep their widths and move, and the canvas grows or
    /// shrinks to match. Only when the columns would stop covering the pane
    /// area does the next column take up the slack. Aligned rows of a grid
    /// follow; `delta` is measured from the widths in `start`.
    private func resizeColumn(at index: Int, by delta: CGFloat, from start: [ObjectIdentifier: CGFloat]) {
        let owner = root
        let count = branches.count
        guard !owner.arranging, delta.isFinite, index > 0, index < count else { return }
        owner.beginManualResize?()
        let span = axisSpan(in: owner)
        var resized = Set<ObjectIdentifier>(), following = Set<ObjectIdentifier>()
        func findLanes(_ node: PaneLayoutController) {
            if node.axis == true {
                let items = node.branches
                let ownSpan = node.axisSpan(in: owner)
                if items.count == count, abs(ownSpan.0 - span.0) < 1, abs(ownSpan.1 - span.1) < 1 {
                    resized.insert(ObjectIdentifier(items[index - 1]))
                    following.insert(ObjectIdentifier(items[index]))
                }
                items.forEach(findLanes)
            } else {
                node.branches.forEach(findLanes)
            }
        }
        findLanes(owner)
        var widths: [ObjectIdentifier: CGFloat] = [:]
        @discardableResult
        func capture(_ node: PaneLayoutController, slack: CGFloat, extra: CGFloat = 0) -> CGFloat {
            let id = ObjectIdentifier(node)
            let addition = extra + (resized.contains(id) ? delta : 0) + (following.contains(id) ? slack : 0)
            let width: CGFloat
            if let vertical = node.axis {
                var total = vertical ? node.dividers : 0
                for child in node.branches {
                    let extra = !vertical || child === node.branches.last ? addition : 0
                    let childWidth = capture(child, slack: slack, extra: extra)
                    total = vertical ? total + childWidth : max(total, childWidth)
                }
                width = total
            } else {
                let original = start[id] ?? node.view.bounds.width
                width = addition < 0 ? max(min(original, node.minimumSize.width), original + addition)
                    : original + addition
            }
            widths[id] = width
            return width
        }
        var width = capture(owner, slack: 0)
        let fill = owner.columnFillWidth?() ?? 0
        if width < fill - 0.5 { width = capture(owner, slack: fill - width) }
        func saveWidths(_ node: PaneLayoutController) {
            if node.axis == true {
                let items = node.branches
                node.laneWeights = items.map { widths[ObjectIdentifier($0)]! }
                items.forEach(saveWidths)
            } else {
                node.branches.forEach(saveWidths)
            }
        }
        saveWidths(owner)
        let revision = owner.layoutRevision
        owner.resizeCanvasWidth?(width)
        if owner.layoutRevision == revision { owner.restoreFractions() }
    }
    private func axisSpan(in owner: PaneLayoutController) -> (CGFloat, CGFloat) {
        guard let split else { return (0, 0) }
        let rect = owner.view.convert(split.bounds, from: split)
        return split.isVertical ? (rect.minX, rect.maxX) : (rect.minY, rect.maxY)
    }
    private func synchronizeRuns(along vertical: Bool, span: (CGFloat, CGFloat), weights: [CGFloat], in owner: PaneLayoutController) {
        if axis == vertical {
            let ownSpan = axisSpan(in: owner)
            let items = branches
            if items.count == weights.count, abs(ownSpan.0 - span.0) < 1, abs(ownSpan.1 - span.1) < 1 {
                laneWeights = weights
            }
            items.forEach { $0.synchronizeRuns(along: vertical, span: span, weights: weights, in: owner) }
        } else {
            branches.forEach { $0.synchronizeRuns(along: vertical, span: span, weights: weights, in: owner) }
        }
    }

    /// Preserve the requested proportions across saves and merges, even
    /// while a small window temporarily forces a pane to its minimum size.
    private func requestedLengths(vertical: Bool, extent proposed: CGFloat? = nil) -> [CGFloat] {
        let total = proposed ?? extent
        return PaneSizing.shares(total: total - dividers, weights: weights(for: total, vertical: vertical),
                                 minima: Array(repeating: 0, count: branches.count))
    }

    var snapshot: PaneLayout {
        guard let vertical = axis, !branches.isEmpty else { return model }
        let lengths = requestedLengths(vertical: vertical)
        return PaneLayout.joinLanes(zip(branches, lengths).map { ($0.snapshot, $1) },
                                    vertical: vertical, divider: divider)
    }

    /// Topology changes rebalance both axes, including perpendicular subgroups.
    func balance() {
        root.equalizeWeights()
        root.restoreFractions()
    }

    func equalizeWeights() {
        guard split != nil else { return }
        laneWeights = Array(repeating: 1, count: branches.count)
        branches.forEach { $0.equalizeWeights() }
    }

    /// Every pane's host view, in layout order.
    var paneViews: [NSView] {
        split == nil ? [view] : branches.flatMap(\.paneViews)
    }

    /// Stacked panes share a column; side-by-side branches add columns.
    var columnCount: Int {
        guard let vertical = axis else { return 1 }
        return vertical ? branches.reduce(0) { $0 + $1.columnCount }
            : branches.map(\.columnCount).max() ?? 1
    }
}
