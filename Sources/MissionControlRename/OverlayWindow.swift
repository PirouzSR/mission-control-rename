import AppKit
import QuartzCore

/// Everything needed to draw one renamed label for one frame. Rects are global,
/// top-left-origin coordinates (the same space as Accessibility and CGWindowList).
struct LabelPlacement {
    enum Mode: Hashable { case collapsed, expanded }

    let key: String
    let mode: Mode
    let displayID: CGDirectDisplayID
    let text: String
    let centerX: CGFloat
    let baselineY: CGFloat
    let scale: CGFloat
    let maxWidth: CGFloat
    /// Area whose native content (the "Desktop N" glyphs, or the whole native pill) is erased.
    let patchRect: CGRect
    /// Our own pill, drawn when the renamed desktop is the current one in the collapsed bar.
    let pillRect: CGRect?
    let opacity: Float
    /// While the name is being edited the editor draws the text; the overlay only erases.
    let hideText: Bool
    /// A pre-rendered patch (from screen capture) used instead of live in-painting, and the
    /// global rect it covers.
    var patchImage: CGImage? = nil
    var patchImageRect: CGRect = .zero

    var nodeID: String { "\(key)|\(mode == .collapsed ? "c" : "e")" }
}

/// A transparent, click-through window covering the top of one display, above Mission
/// Control's Spaces bar, that hosts the patch/pill/text layers for renamed desktops.
final class OverlayWindow: NSWindow {
    /// Above Mission Control's bar (14) and tiles (15) but below its event shield (19),
    /// so windows dragged across the bar still pass over our labels like native ones.
    static let windowLevel = NSWindow.Level(rawValue: 17)
    static let height: CGFloat = 300

    let displayID: CGDirectDisplayID
    private let root: CALayer
    /// Holds every label; hidden and faded as a whole while Mission Control animates.
    /// The live-sampling trigger stays outside it so it is never hidden.
    private let content = CALayer()
    /// One group per label mode. The collapsed group carries the open/close slide as a
    /// render-server animation, so it stays in sync even when our process can't draw.
    private let groups: [LabelPlacement.Mode: ModeGroup] = [.collapsed: ModeGroup(), .expanded: ModeGroup()]
    private var nodes: [String: LabelNode] = [:]
    /// Global top-left coordinate of this window's top-left corner.
    private var originGlobal: CGPoint = .zero

    init(displayID: CGDirectDisplayID) {
        self.displayID = displayID
        let view = FlippedView(frame: .zero)
        view.wantsLayer = true
        root = view.layer!
        super.init(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: .borderless, backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        level = OverlayWindow.windowLevel
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        animationBehavior = .none

        // A flipped, layer-backed view: AppKit flips its backing layer so sublayers use
        // top-left coordinates, matching Accessibility and CGWindowList.
        root.actions = InpaintLayer.noActions
        content.actions = InpaintLayer.noActions
        content.addSublayer(groups[.expanded]!.layer)
        content.addSublayer(groups[.collapsed]!.layer)
        root.addSublayer(content)
        if let trigger = InpaintLayer.makeLiveSamplingTrigger() {
            // Bottom-left corner, far from any label.
            trigger.frame.origin = CGPoint(x: 0, y: OverlayWindow.height - 2)
            root.addSublayer(trigger)
        }
        contentView = view
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    /// The overlay must cover the menu bar area too; never let AppKit push it down.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    /// Positions the window over the top of its display. Returns false if the display is gone.
    @discardableResult
    func fitToDisplay() -> Bool {
        guard let screen = NSScreen.screens.first(where: { $0.displayID == displayID }) else { return false }
        let frame = NSRect(x: screen.frame.minX, y: screen.frame.maxY - OverlayWindow.height, width: screen.frame.width, height: OverlayWindow.height)
        if self.frame != frame { setFrame(frame, display: false) }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? screen.frame.maxY
        originGlobal = CGPoint(x: screen.frame.minX, y: primaryHeight - screen.frame.maxY)
        let scale = screen.backingScaleFactor
        content.frame = CGRect(origin: .zero, size: frame.size)
        for group in groups.values { group.resize(to: frame.size, scale: scale) }
        return true
    }

    /// Runs (or with nil, removes) the slide animation of the collapsed labels.
    func setCollapsedSlide(_ animation: CAAnimation?) {
        let layer = groups[.collapsed]!.layer
        if let animation {
            layer.add(animation, forKey: "slide")
        } else {
            layer.removeAnimation(forKey: "slide")
        }
    }

    /// Sets the opacity of every label at once. Fades are stepped by the caller each frame:
    /// a render-server animation started after a Mission Control transition never runs (the
    /// window server keeps showing its first frame), which would leave the labels invisible.
    func setContentOpacity(_ opacity: Float) {
        guard content.opacity != opacity else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        content.opacity = opacity
        CATransaction.commit()
    }

    func apply(_ placements: [LabelPlacement]) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var seen = Set<String>()
        for placement in placements {
            seen.insert(placement.nodeID)
            let node = nodes[placement.nodeID] ?? makeNode(placement.nodeID, mode: placement.mode)
            node.update(placement, origin: originGlobal, scale: backingScaleFactor)
        }
        for (id, node) in nodes where !seen.contains(id) {
            node.remove()
            nodes.removeValue(forKey: id)
        }
        CATransaction.commit()
    }

    func clear() {
        guard !nodes.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        nodes.values.forEach { $0.remove() }
        nodes.removeAll()
        CATransaction.commit()
    }

    private func makeNode(_ id: String, mode: LabelPlacement.Mode) -> LabelNode {
        let group = groups[mode]!
        let node = LabelNode(patchParent: group.patches, pillParent: group.pills, textParent: group.texts)
        nodes[id] = node
        return node
    }
}

/// Patches, pills and texts of one label mode, stacked in that order.
private final class ModeGroup {
    let layer = CALayer()
    let patches = CALayer()
    let pills = CALayer()
    let texts = CALayer()

    init() {
        layer.actions = InpaintLayer.noActions
        for container in [patches, pills, texts] {
            container.actions = InpaintLayer.noActions
            layer.addSublayer(container)
        }
    }

    func resize(to size: CGSize, scale: CGFloat) {
        for container in [layer, patches, pills, texts] {
            container.frame = CGRect(origin: .zero, size: size)
            container.contentsScale = scale
        }
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// The layers that make up one renamed label.
private final class LabelNode {
    let patch = InpaintLayer()
    let imagePatch = CALayer()
    let pill = PillLayer()
    let text = LabelTextLayer()

    init(patchParent: CALayer, pillParent: CALayer, textParent: CALayer) {
        imagePatch.actions = InpaintLayer.noActions
        imagePatch.contentsGravity = .resize
        patchParent.addSublayer(patch)
        patchParent.addSublayer(imagePatch)
        pillParent.addSublayer(pill)
        textParent.addSublayer(text)
    }

    func update(_ p: LabelPlacement, origin: CGPoint, scale: CGFloat) {
        func local(_ r: CGRect) -> CGRect { r.offsetBy(dx: -origin.x, dy: -origin.y) }

        if let image = p.patchImage {
            patch.isHidden = true
            imagePatch.isHidden = false
            if imagePatch.contents.map({ ($0 as AnyObject) !== image }) ?? true { imagePatch.contents = image }
            imagePatch.frame = local(p.patchImageRect)
            imagePatch.opacity = p.opacity
        } else {
            imagePatch.isHidden = true
            imagePatch.contents = nil
            patch.isHidden = false
            patch.frame = local(p.patchRect).integralToHalfPoints()
            patch.opacity = p.opacity
        }

        if let pillRect = p.pillRect {
            pill.isHidden = false
            pill.frame = local(pillRect)
            pill.opacity = p.opacity
        } else {
            pill.isHidden = true
        }

        // The text layer spans a generous box around the label; drawing is positioned inside it.
        let boxWidth = min(p.maxWidth, 2000) + 8
        let box = CGRect(x: p.centerX - boxWidth / 2, y: p.baselineY - 24, width: boxWidth, height: 32)
        let localBox = local(box)
        // Keep the box on whole points so glyph rasterization stays stable while moving vertically.
        let snapped = CGRect(x: localBox.minX.rounded(.down), y: localBox.minY.rounded(.down), width: boxWidth.rounded(.up) + 1, height: 32)
        text.contentsScale = scale
        text.frame = snapped
        text.text = p.text
        text.scale = p.scale
        text.maxWidth = p.maxWidth
        text.centerOffset = (localBox.minX - snapped.minX) + (localBox.width - snapped.width) / 2
        text.baselineFromTop = (p.baselineY - origin.y) - snapped.minY
        text.opacity = p.opacity
        text.isHidden = p.hideText
    }

    func remove() {
        patch.removeFromSuperlayer()
        imagePatch.removeFromSuperlayer()
        pill.removeFromSuperlayer()
        text.removeFromSuperlayer()
    }
}

extension CGRect {
    /// Snaps the rect outward to the half-point pixel grid of a 2× display.
    func integralToHalfPoints() -> CGRect {
        let minX = (self.minX * 2).rounded(.down) / 2
        let minY = (self.minY * 2).rounded(.down) / 2
        let maxX = (self.maxX * 2).rounded(.up) / 2
        let maxY = (self.maxY * 2).rounded(.up) / 2
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
}
