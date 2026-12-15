import AppKit
import QuartzCore

/// Animate pictures of the panes in one coordinate space. The real split tree
/// can settle immediately without clipping moving panes at its new dividers.
@MainActor
final class PaneCloseTransition: NSView {
    static let duration: TimeInterval = 0.32
    private var pictures: [UUID: PaneTransitionPicture] = [:]
    private var completion: (() -> Void)?
    private(set) var isAnimating = false

    static func capture(_ panes: [(UUID, NSView)], in container: NSView,
                        continuing previous: PaneCloseTransition? = nil) -> PaneCloseTransition? {
        guard container.window?.isVisible == true,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return nil }
        let transition = PaneCloseTransition(frame: container.bounds)
        // Include the neighboring viewport so a previously offscreen pane
        // can slide in when the canvas shrinks or scroll position clamps.
        let nearby = container.bounds.insetBy(dx: -container.bounds.width, dy: -container.bounds.height)
        for (id, pane) in panes {
            let rect = container.convert(pane.bounds, from: pane)
            guard rect.intersects(nearby), rect.width > 0, rect.height > 0 else { continue }
            let existing = previous?.pictures[id]
            let start = existing?.layer?.presentation()?.frame ?? existing?.frame ?? rect
            let picture = PaneTransitionPicture(frame: start, pane: pane, continuing: existing)
            transition.pictures[id] = picture
            transition.addSubview(picture)
        }
        return transition.pictures.isEmpty ? nil : transition
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError("Not implemented") }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        (InterfaceStyle.isBreathe ? FeedPalette.backdrop : FeedPalette.canvas).setFill()
        dirtyRect.fill()
    }

    func animate(closing id: UUID, to destinations: [UUID: NSRect],
                 completion: @escaping () -> Void) {
        self.completion = completion
        isAnimating = true
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.duration
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 0.7, 0.18, 1)
            for (paneID, picture) in pictures {
                if paneID == id {
                    picture.shrinkAway()
                } else if let destination = destinations[paneID] {
                    picture.animator().frame = destination
                } else {
                    picture.animator().alphaValue = 0
                }
            }
        }
        // As the slide settles, blend into the already reflowed live panes.
        // This also clears the overlay on time when no surviving frame moved.
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = Self.duration
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.75, 0, 0.8, 0.15)
            self.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated { self?.cancel() }
        })
    }

    func cancel() {
        isAnimating = false
        layer?.removeAllAnimations()
        pictures.values.forEach { $0.layer?.removeAllAnimations() }
        removeFromSuperview()
        let callback = completion
        completion = nil
        callback?()
    }
}

/// A clipped, unscaled copy of the already-displayed layers. Core Animation
/// keeps the backing stores alive while the live panes move and redraw.
@MainActor
final class PaneTransitionPicture: NSView {
    private let content: CALayer

    init(frame: NSRect, pane: NSView, continuing previous: PaneTransitionPicture?) {
        if let previous {
            content = previous.content
            content.removeFromSuperlayer()
        } else if let layer = pane.layer {
            content = Self.copyLayer(layer)
        } else {
            // Plain non-layer-backed views have no backing stores to retain.
            let fallback = CALayer()
            fallback.frame = pane.bounds
            if let bitmap = pane.bitmapImageRepForCachingDisplay(in: pane.bounds) {
                pane.cacheDisplay(in: pane.bounds, to: bitmap)
                fallback.contents = bitmap.cgImage
            }
            content = fallback
        }
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = InterfaceStyle.hasRoundedPanes ? PaneSurface.radius : 0
        layer?.masksToBounds = true
        layer?.backgroundColor = FeedPalette.canvas.cgColor
        setAccessibilityElement(false)
        content.frame.origin = NSPoint(x: 0, y: bounds.height - content.bounds.height)
        content.autoresizingMask = [.layerMinYMargin]
        layer?.addSublayer(content)
    }
    required init?(coder: NSCoder) { fatalError("Not implemented") }

    // Do not retain an AppKit delegate, its views or any active animations.
    private static func copyLayer(_ layer: CALayer) -> CALayer {
        let result: CALayer
        if let gradient = layer as? CAGradientLayer {
            let copy = CAGradientLayer()
            copy.colors = gradient.colors
            copy.startPoint = gradient.startPoint
            copy.endPoint = gradient.endPoint
            copy.locations = gradient.locations
            result = copy
        } else if let shape = layer as? CAShapeLayer {
            let copy = CAShapeLayer()
            copy.path = shape.path
            copy.fillColor = shape.fillColor
            copy.strokeColor = shape.strokeColor
            copy.lineWidth = shape.lineWidth
            result = copy
        } else { result = CALayer() }
        result.contents = layer.contents
        result.contentsScale = layer.contentsScale
        result.contentsRect = layer.contentsRect
        result.contentsGravity = layer.contentsGravity
        result.contentsCenter = layer.contentsCenter
        result.backgroundColor = layer.backgroundColor
        result.isGeometryFlipped = layer.isGeometryFlipped
        result.opacity = layer.opacity
        result.transform = layer.transform
        result.anchorPoint = layer.anchorPoint
        result.bounds = layer.bounds
        result.position = layer.position
        result.masksToBounds = layer.masksToBounds
        result.mask = layer.mask.map(copyLayer)
        result.cornerRadius = layer.cornerRadius
        result.cornerCurve = layer.cornerCurve
        result.borderColor = layer.borderColor
        result.borderWidth = layer.borderWidth
        for child in layer.sublayers ?? [] where !child.isHidden && child.opacity > 0 {
            result.addSublayer(copyLayer(child))
        }
        return result
    }

    func shrinkAway() {
        guard let layer else { return }
        let dx = (0.5 - layer.anchorPoint.x) * layer.bounds.width
        let dy = (0.5 - layer.anchorPoint.y) * layer.bounds.height
        var transform = CATransform3DMakeTranslation(dx, dy, 0)
        transform = CATransform3DScale(transform, 0.72, 0.72, 1)
        transform = CATransform3DTranslate(transform, -dx, -dy, 0)
        let shrink = CABasicAnimation(keyPath: "transform")
        shrink.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
        shrink.toValue = NSValue(caTransform3D: transform)
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1; fade.toValue = 0
        let dismissal = CAAnimationGroup()
        dismissal.animations = [shrink, fade]
        dismissal.duration = 0.24
        dismissal.timingFunction = CAMediaTimingFunction(controlPoints: 0.4, 0, 0.2, 1)
        dismissal.fillMode = .forwards
        dismissal.isRemovedOnCompletion = false
        layer.add(dismissal, forKey: "paneDismiss")
    }
}
