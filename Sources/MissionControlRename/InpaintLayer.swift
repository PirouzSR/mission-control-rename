import AppKit
import QuartzCore

/// Erases whatever is drawn beneath it (the native "Desktop N" text) by rebuilding the
/// background from the pixels just outside its left and right edges — entirely inside the
/// window server, live, with no screen capture.
///
/// How it works:
/// 1. A stack of thin horizontal `CABackdropLayer` strips, each with a large `zoom`.
///    A zoomed backdrop shows the pixel at its left edge across its left half and the
///    pixel at its right edge across its right half, row by row, so the glyphs vanish.
/// 2. A second backdrop on top samples that result (in-window only) and blurs it with
///    hard edges, turning the left/right step into a smooth ramp.
///
/// The Spaces bar background is a heavily blurred wallpaper, so a horizontal ramp between
/// the two edges reproduces it faithfully.
final class InpaintLayer: CALayer {
    private static let backdropClass: CALayer.Type? = NSClassFromString("CABackdropLayer") as? CALayer.Type
    private static let filterClass: NSObject.Type? = NSClassFromString("CAFilter") as? NSObject.Type

    static var isSupported: Bool { backdropClass != nil && filterClass != nil }

    private var strips: [CALayer] = []
    private var smoother: CALayer?
    private var builtSize: CGSize = .zero
    private let stripHeight: CGFloat

    init(stripHeight: CGFloat = 1) {
        self.stripHeight = stripHeight
        super.init()
        masksToBounds = false
        actions = InpaintLayer.noActions
    }

    override init(layer: Any) {
        self.stripHeight = (layer as? InpaintLayer)?.stripHeight ?? 1
        super.init(layer: layer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    static let noActions: [String: CAAction] = [
        "position": NSNull(), "bounds": NSNull(), "frame": NSNull(), "opacity": NSNull(),
        "hidden": NSNull(), "sublayers": NSNull(), "contents": NSNull(), "transform": NSNull(),
    ]

    override var bounds: CGRect {
        didSet { if bounds.size != builtSize { rebuild() } }
    }

    private func rebuild() {
        builtSize = bounds.size
        strips.forEach { $0.removeFromSuperlayer() }
        strips.removeAll()
        smoother?.removeFromSuperlayer()
        smoother = nil
        guard let backdropClass = InpaintLayer.backdropClass,
              bounds.width >= 2, bounds.height >= 1 else { return }

        // Stage 1: edge-clamped strips.
        var y: CGFloat = 0
        while y < bounds.height - 0.01 {
            let h = min(stripHeight, bounds.height - y)
            let strip = backdropClass.init()
            strip.setValue(true, forKey: "windowServerAware")
            strip.setValue(4.0, forKey: "zoom")
            strip.actions = InpaintLayer.noActions
            strip.frame = CGRect(x: 0, y: y, width: bounds.width, height: h)
            addSublayer(strip)
            strips.append(strip)
            y += h
        }

        // Stage 2: smooth the step with a hard-edged blur of the in-window result.
        let smooth = backdropClass.init()
        smooth.setValue(false, forKey: "windowServerAware")
        smooth.actions = InpaintLayer.noActions
        smooth.frame = CGRect(origin: .zero, size: bounds.size)
        if let blur = InpaintLayer.makeFilter("gaussianBlur") {
            blur.setValue(max(4, bounds.width / 4), forKey: "inputRadius")
            blur.setValue(true, forKey: "inputHardEdges")
            smooth.filters = [blur]
        }
        addSublayer(smooth)
        smoother = smooth
    }

    /// The window server only composites window-server-sampling backdrops live (rather than
    /// just in screenshots) for a window that also contains a *filtered* one, such as a blur.
    /// This returns a tiny, visually inert blur backdrop to put in every window that uses
    /// backdrops; without it the patches show nothing on screen.
    static func makeLiveSamplingTrigger() -> CALayer? {
        guard let layer = makeBackdrop(windowServerAware: true), let blur = makeFilter("gaussianBlur") else { return nil }
        blur.setValue(1, forKey: "inputRadius")
        layer.filters = [blur]
        layer.actions = noActions
        layer.frame = CGRect(x: 0, y: 0, width: 2, height: 2)
        return layer
    }

    static func makeBackdrop(windowServerAware: Bool) -> CALayer? {
        guard let backdropClass else { return nil }
        let layer = backdropClass.init()
        layer.setValue(windowServerAware, forKey: "windowServerAware")
        return layer
    }

    static func makeFilter(_ type: String) -> NSObject? {
        guard let filterClass else { return nil }
        let selector = NSSelectorFromString("filterWithType:")
        guard (filterClass as AnyObject).responds(to: selector) else { return nil }
        return (filterClass as AnyObject).perform(selector, with: type)?.takeUnretainedValue() as? NSObject
    }
}
