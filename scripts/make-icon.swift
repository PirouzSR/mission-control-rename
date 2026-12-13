// Draws the app icon and writes Resources/AppIcon.icns.
// Usage: swift scripts/make-icon.swift   (run from the repository root)
import AppKit

let canvas: CGFloat = 1024

func roundedRect(_ rect: CGRect, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

func linearGradient(_ ctx: CGContext, _ colors: [CGColor], from: CGPoint, to: CGPoint) {
    let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: nil)!
    ctx.drawLinearGradient(gradient, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}

func drawIcon(_ ctx: CGContext) {
    // Body on Apple's macOS icon grid: 824 pt square, 100 pt margin.
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let bodyPath = roundedRect(body, 185)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: color(0x000000, 0.35))
    ctx.addPath(bodyPath); ctx.setFillColor(color(0x3B3FB6)); ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(bodyPath); ctx.clip()
    // Wallpaper-like backdrop.
    linearGradient(ctx, [color(0x6FA8FF), color(0x5A63E8), color(0x3A2C9E)],
                   from: CGPoint(x: body.midX, y: body.maxY), to: CGPoint(x: body.midX, y: body.minY))

    // The Spaces bar: a frosted band across the top.
    let bar = CGRect(x: body.minX, y: 560, width: body.width, height: body.maxY - 560)
    ctx.setFillColor(color(0xFFFFFF, 0.16)); ctx.fill(bar)
    ctx.setFillColor(color(0xFFFFFF, 0.28)); ctx.fill(CGRect(x: bar.minX, y: bar.minY, width: bar.width, height: 3))

    // Three desktop thumbnails; the middle one is the current desktop.
    let thumbSize = CGSize(width: 192, height: 126)
    let gap: CGFloat = 40
    let rowWidth = thumbSize.width * 3 + gap * 2
    let thumbY: CGFloat = 680
    for i in 0..<3 {
        let rect = CGRect(x: body.midX - rowWidth / 2 + CGFloat(i) * (thumbSize.width + gap), y: thumbY,
                          width: thumbSize.width, height: thumbSize.height)
        ctx.saveGState()
        ctx.addPath(roundedRect(rect, 16)); ctx.clip()
        let wallpapers: [[UInt32]] = [[0xFFB36B, 0xE5527A], [0x7FD1FF, 0x3E7BE0], [0xB18CFF, 0x5B3FC4]]
        linearGradient(ctx, wallpapers[i].map { color($0) },
                       from: CGPoint(x: rect.midX, y: rect.maxY), to: CGPoint(x: rect.midX, y: rect.minY))
        // A window on each desktop.
        let window = CGRect(x: rect.minX + 30, y: rect.minY + 24, width: rect.width - 70, height: rect.height - 48)
        ctx.addPath(roundedRect(window, 8)); ctx.setFillColor(color(0xFFFFFF, 0.92)); ctx.fillPath()
        ctx.setFillColor(color(0xE6E6EB)); ctx.fill(CGRect(x: window.minX, y: window.maxY - 16, width: window.width, height: 16))
        ctx.restoreGState()
        if i == 1 {
            ctx.addPath(roundedRect(rect.insetBy(dx: -9, dy: -9), 24))
            ctx.setStrokeColor(color(0x0A84FF)); ctx.setLineWidth(10); ctx.strokePath()
        }
        // Default labels under the side thumbnails.
        if i != 1 {
            let label = CGRect(x: rect.midX - 62, y: thumbY - 58, width: 124, height: 18)
            ctx.addPath(roundedRect(label, 9)); ctx.setFillColor(color(0xFFFFFF, 0.75)); ctx.fillPath()
        }
    }

    // The renamed desktop's label, being edited.
    let field = CGRect(x: body.midX - 300, y: 250, width: 600, height: 196)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -6), blur: 18, color: color(0x000000, 0.25))
    ctx.addPath(roundedRect(field, 46)); ctx.setFillColor(color(0xFFFFFF)); ctx.fillPath()
    ctx.restoreGState()

    let font = NSFont.systemFont(ofSize: 132, weight: .semibold)
    let text = NSAttributedString(string: "Work", attributes: [.font: font, .foregroundColor: NSColor(cgColor: color(0x1C1C1E))!])
    let line = CTLineCreateWithAttributedString(text)
    let textWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    let caretGap: CGFloat = 14, caretWidth: CGFloat = 12
    let startX = field.midX - (textWidth + caretGap + caretWidth) / 2
    let baseline = field.midY - 46
    ctx.textPosition = CGPoint(x: startX, y: baseline)
    CTLineDraw(line, ctx)
    ctx.addPath(roundedRect(CGRect(x: startX + textWidth + caretGap, y: baseline - 20, width: caretWidth, height: 150), 6))
    ctx.setFillColor(color(0x0A84FF)); ctx.fillPath()

    ctx.restoreGState()
}

func render(size: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!.cgContext
    ctx.scaleBy(x: CGFloat(size) / canvas, y: CGFloat(size) / canvas)
    ctx.interpolationQuality = .high
    drawIcon(ctx)
    return rep.representation(using: .png, properties: [:])!
}

let fm = FileManager.default
let iconset = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("AppIcon.iconset")
try? fm.removeItem(at: iconset)
try fm.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try render(size: base).write(to: iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    try render(size: base * 2).write(to: iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
let output = URL(fileURLWithPath: "Resources/AppIcon.icns")
let task = Process()
task.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
task.arguments = ["-c", "icns", iconset.path, "-o", output.path]
try task.run(); task.waitUntilExit()
guard task.terminationStatus == 0 else { fatalError("iconutil failed") }
if CommandLine.arguments.count > 1 {
    try render(size: 1024).write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
}
print("Wrote \(output.path)")
