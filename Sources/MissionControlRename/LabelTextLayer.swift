import AppKit
import CoreText
import QuartzCore

/// Typesetting shared by the overlay labels, the editor and the patch geometry, so all
/// three agree exactly with the native Spaces bar labels.
enum LabelTypography {
    static var font: NSFont { NSFont.systemFont(ofSize: Metrics.fontSize) }

    static func line(_ text: String) -> CTLine {
        let attributed = NSAttributedString(string: text, attributes: [
            .font: font,
            .foregroundColor: Debug.tint ? NSColor(srgbRed: 0, green: 1, blue: 0, alpha: 1) : NSColor.white,
        ])
        return CTLineCreateWithAttributedString(attributed)
    }

    /// Typographic advance width of `text` at the unscaled 12 pt size.
    static func width(_ text: String) -> CGFloat {
        CGFloat(CTLineGetTypographicBounds(line(text), nil, nil, nil))
    }

    /// Glyph ink bounds relative to the baseline origin (y up), unscaled.
    static func inkBounds(_ text: String) -> CGRect {
        CTLineGetImageBounds(line(text), nil)
    }

    /// A line truncated with "…" so that its scaled width fits `maxWidth`.
    static func fittedLine(_ text: String, scale: CGFloat, maxWidth: CGFloat) -> CTLine {
        let full = line(text)
        let width = CGFloat(CTLineGetTypographicBounds(full, nil, nil, nil)) * scale
        guard width > maxWidth, maxWidth > 0 else { return full }
        let ellipsis = line("…")
        return CTLineCreateTruncatedLine(full, Double(maxWidth / scale), .end, ellipsis) ?? full
    }
}

/// Draws one label exactly the way WindowManager does: SF 12 pt regular, white,
/// grayscale-antialiased, optionally scaled (8/7 in the collapsed bar).
final class LabelTextLayer: CALayer {
    var text: String = "" { didSet { if text != oldValue { setNeedsDisplay() } } }
    var scale: CGFloat = 1 { didSet { if scale != oldValue { setNeedsDisplay() } } }
    var maxWidth: CGFloat = .greatestFiniteMagnitude { didSet { if maxWidth != oldValue { setNeedsDisplay() } } }
    /// Baseline position measured from the layer's top edge (layer uses top-left geometry).
    var baselineFromTop: CGFloat = 0 { didSet { if baselineFromTop != oldValue { setNeedsDisplay() } } }
    /// Horizontal nudge applied to the centered line.
    var centerOffset: CGFloat = 0 { didSet { if centerOffset != oldValue { setNeedsDisplay() } } }

    override init() {
        super.init()
        needsDisplayOnBoundsChange = true
        actions = InpaintLayer.noActions
        isOpaque = false
    }

    override init(layer: Any) { super.init(layer: layer) }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Width the drawn (possibly truncated) text occupies, in points.
    var renderedWidth: CGFloat {
        let line = LabelTypography.fittedLine(text, scale: scale, maxWidth: maxWidth)
        return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) * scale
    }

    override func draw(in ctx: CGContext) {
        guard !text.isEmpty else { return }
        let line = LabelTypography.fittedLine(text, scale: scale, maxWidth: maxWidth)
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) * scale

        ctx.saveGState()
        // Native labels are drawn without font smoothing (no stem darkening).
        ctx.setShouldSmoothFonts(false)
        ctx.setAllowsFontSmoothing(false)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSubpixelPositioning(true)
        ctx.setShouldSubpixelPositionFonts(true)

        // The layer's backing context is flipped to match top-left geometry; CoreText draws y-up.
        let flipped = contentsAreFlipped()
        if !flipped {
            ctx.translateBy(x: 0, y: bounds.height)
            ctx.scaleBy(x: 1, y: -1)
        }
        // Sub-pixel positioned, like the native labels.
        let x = (bounds.width - width) / 2 + centerOffset
        ctx.translateBy(x: x, y: baselineFromTop)
        ctx.scaleBy(x: scale, y: -scale)
        ctx.textPosition = .zero
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}

/// The "current desktop" pill of the collapsed Spaces bar: it brightens whatever is
/// behind it by a constant amount. Our in-painting patch lives in the same window, so a
/// backdrop that samples the in-window result and adds brightness reproduces it exactly.
final class PillLayer: CALayer {
    private let backdrop: CALayer?

    /// - Parameter samplesWindowServer: false to brighten what is beneath it in its own
    ///   window (the overlay's in-painted patch); true to brighten the screen beneath (the
    ///   editor, which has nothing of its own underneath).
    init(samplesWindowServer: Bool = false) {
        backdrop = InpaintLayer.makeBackdrop(windowServerAware: samplesWindowServer)
        super.init()
        actions = InpaintLayer.noActions
        if let backdrop {
            backdrop.actions = InpaintLayer.noActions
            if let filter = InpaintLayer.makeFilter(Self.filterType) {
                filter.setValue(Self.amount, forKey: "inputAmount")
                backdrop.filters = [filter]
            }
            backdrop.cornerRadius = Metrics.pillCornerRadius
            backdrop.cornerCurve = .continuous
            backdrop.masksToBounds = true
            addSublayer(backdrop)
        }
    }

    private static let filterType = "colorBrightness"
    private static let amount = Double(Metrics.pillAdditiveLevel)

    override init(layer: Any) {
        backdrop = nil
        super.init(layer: layer)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layoutSublayers() {
        super.layoutSublayers()
        backdrop?.frame = bounds
    }

    override var bounds: CGRect {
        didSet { backdrop?.frame = CGRect(origin: .zero, size: bounds.size) }
    }
}
