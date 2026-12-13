import AppKit
import CoreMedia
import CoreVideo
import ScreenCaptureKit

/// Live video of the top of one display while Mission Control's Spaces bar is expanded.
///
/// While the bar is expanded, macOS stops compositing window-server backdrops live, so the
/// labels' in-painting can't sample the screen there. Instead this records the bar (our own
/// windows excluded) and rebuilds the background under each native "Desktop N" label from
/// the pixels just left and right of it, frame by frame.
///
/// Requires the Screen Recording permission. Without it, `isAvailable` is false and the
/// caller leaves expanded labels native.
final class BarCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    /// One captured frame of the band at the top of the display.
    final class Frame {
        let buffer: CVPixelBuffer
        /// Global, top-left-origin rect (points) the frame covers.
        let rect: CGRect
        let scale: CGFloat
        let sequence: Int
        let time: CFTimeInterval

        init(buffer: CVPixelBuffer, rect: CGRect, scale: CGFloat, sequence: Int, time: CFTimeInterval) {
            self.buffer = buffer
            self.rect = rect
            self.scale = scale
            self.sequence = sequence
            self.time = time
        }
    }

    static var isAvailable: Bool { CGPreflightScreenCaptureAccess() }

    /// Called on the main thread whenever a new frame arrives.
    var onFrame: (() -> Void)?

    private let queue = DispatchQueue(label: "MissionControlRename.capture", qos: .userInteractive)
    private let lock = NSLock()
    private var _latest: Frame?
    private var stream: SCStream?
    private var startToken = 0
    private var sequence = 0
    private var captureRect: CGRect = .zero
    private var captureScale: CGFloat = 2
    private(set) var displayID: CGDirectDisplayID?

    var latest: Frame? {
        lock.lock(); defer { lock.unlock() }
        return _latest
    }

    var isRunning: Bool { displayID != nil }

    /// Starts recording `rect` (global top-left points, within the display) if not already.
    func start(displayID: CGDirectDisplayID, displayFrame: CGRect, height: CGFloat) {
        guard Self.isAvailable else { return }
        if self.displayID == displayID { return }
        stop()
        self.displayID = displayID
        startToken += 1
        let token = startToken
        let rect = CGRect(x: displayFrame.minX, y: displayFrame.minY, width: displayFrame.width, height: min(height, displayFrame.height))
        let scale = NSScreen.screens.first { $0.displayID == displayID }?.backingScaleFactor ?? 2
        captureRect = rect
        captureScale = scale

        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { [weak self] content, error in
            DispatchQueue.main.async {
                guard let self, self.startToken == token else { return }
                guard let content, let display = content.displays.first(where: { $0.displayID == displayID }) else {
                    Debug.log("capture: no shareable content (\(error?.localizedDescription ?? "nil"))")
                    self.displayID = nil
                    return
                }
                let ownApps = content.applications.filter { $0.processID == getpid() }
                let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
                let config = SCStreamConfiguration()
                config.sourceRect = CGRect(x: rect.minX - displayFrame.minX, y: rect.minY - displayFrame.minY, width: rect.width, height: rect.height)
                config.width = Int(rect.width * scale)
                config.height = Int(rect.height * scale)
                config.pixelFormat = kCVPixelFormatType_32BGRA
                config.colorSpaceName = CGColorSpace.sRGB
                config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
                config.queueDepth = 4
                config.showsCursor = false
                config.capturesAudio = false
                let stream = SCStream(filter: filter, configuration: config, delegate: self)
                do {
                    try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.queue)
                } catch {
                    Debug.log("capture: addStreamOutput failed \(error)")
                    self.displayID = nil
                    return
                }
                self.stream = stream
                stream.startCapture { error in
                    if let error {
                        Debug.log("capture: start failed \(error)")
                        DispatchQueue.main.async { if self.startToken == token { self.stop() } }
                    } else {
                        Debug.log("capture: started")
                    }
                }
            }
        }
    }

    func stop() {
        startToken += 1
        displayID = nil
        if let stream {
            stream.stopCapture { _ in }
            self.stream = nil
        }
        lock.lock(); _latest = nil; lock.unlock()
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let statusRaw = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: statusRaw), status == .complete,
              let buffer = sampleBuffer.imageBuffer else { return }
        lock.lock()
        sequence += 1
        _latest = Frame(buffer: buffer, rect: captureRect, scale: captureScale, sequence: sequence, time: CACurrentMediaTime())
        lock.unlock()
        DispatchQueue.main.async { [weak self] in self?.onFrame?() }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Debug.log("capture: stopped with error \(error)")
        DispatchQueue.main.async { [weak self] in
            guard let self, self.stream === stream else { return }
            self.stream = nil
            self.displayID = nil
        }
    }

    // MARK: In-painting

    /// The background under `patch` (global points) with whatever is drawn inside it removed:
    /// each row is a ramp between the pixels just outside its left and right edges, then
    /// smoothed vertically. Returns the image and the pixel-aligned rect (global points) it
    /// covers, or nil if the patch isn't fully inside the frame.
    /// The two smoothed edge columns that fully determine a patch (see `inpaint`).
    struct Edges {
        let left: [Float]
        let right: [Float]
        let width: Int
        let rect: CGRect

        /// Whether two patches would look the same (so the old image can be kept).
        func matches(_ other: Edges) -> Bool {
            guard width == other.width, left.count == other.left.count, rect == other.rect else { return false }
            for i in left.indices where abs(left[i] - other.left[i]) > 0.75 || abs(right[i] - other.right[i]) > 0.75 { return false }
            return true
        }
    }

    static func inpaint(_ patch: CGRect, from frame: Frame) -> (image: CGImage, rect: CGRect)? {
        guard let edges = edges(of: patch, in: frame), let image = render(edges) else { return nil }
        return (image, edges.rect)
    }

    static func edges(of patch: CGRect, in frame: Frame) -> Edges? {
        let buffer = frame.buffer
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let s = frame.scale
        let x0 = Int(((patch.minX - frame.rect.minX) * s).rounded(.down))
        let x1 = Int(((patch.maxX - frame.rect.minX) * s).rounded(.up))
        let y0 = Int(((patch.minY - frame.rect.minY) * s).rounded(.down))
        let y1 = Int(((patch.maxY - frame.rect.minY) * s).rounded(.up))
        let edge = 2
        guard x0 - edge >= 0, x1 + edge <= width, y0 >= 0, y1 <= height, x1 > x0, y1 > y0 else { return nil }
        let w = x1 - x0, h = y1 - y0
        let src = base.assumingMemoryBound(to: UInt8.self)

        // Each row is a straight ramp between its left and right edge colors, so smoothing
        // the patch vertically is the same as smoothing just those two edge columns.
        func edgeColumn(_ startX: Int) -> [Float] {
            var column = [Float](repeating: 0, count: h * 3)
            for row in 0..<h {
                let line = src + (y0 + row) * rowBytes
                for k in 0..<edge {
                    let px = line + (startX + k) * 4
                    column[row * 3] += Float(px[0]); column[row * 3 + 1] += Float(px[1]); column[row * 3 + 2] += Float(px[2])
                }
            }
            for i in column.indices { column[i] /= Float(edge) }
            // Two passes of a 5-tap box, clamped at the ends: hides row-to-row noise without
            // flattening the bar's vertical gradient.
            for _ in 0..<2 {
                var smoothed = column
                for row in 0..<h {
                    for c in 0..<3 {
                        var sum: Float = 0
                        for d in -2...2 { sum += column[min(max(row + d, 0), h - 1) * 3 + c] }
                        smoothed[row * 3 + c] = sum / 5
                    }
                }
                column = smoothed
            }
            return column
        }
        let left = edgeColumn(x0 - edge), right = edgeColumn(x1)
        let aligned = CGRect(x: frame.rect.minX + CGFloat(x0) / s, y: frame.rect.minY + CGFloat(y0) / s,
                             width: CGFloat(w) / s, height: CGFloat(h) / s)
        return Edges(left: left, right: right, width: w, rect: aligned)
    }

    static func render(_ edges: Edges) -> CGImage? {
        let left = edges.left, right = edges.right
        let w = edges.width, h = left.count / 3
        guard w > 0, h > 0 else { return nil }
        var bytes = [UInt8](repeating: 255, count: w * h * 4)
        bytes.withUnsafeMutableBufferPointer { out in
            for row in 0..<h {
                let l = (left[row * 3], left[row * 3 + 1], left[row * 3 + 2])
                let r = (right[row * 3], right[row * 3 + 1], right[row * 3 + 2])
                for col in 0..<w {
                    let t = (Float(col) + 0.5) / Float(w)
                    let o = (row * w + col) * 4
                    // BGRA in, BGRA (little-endian, alpha ignored) out.
                    out[o] = UInt8(min(max((l.0 + (r.0 - l.0) * t).rounded(), 0), 255))
                    out[o + 1] = UInt8(min(max((l.1 + (r.1 - l.1) * t).rounded(), 0), 255))
                    out[o + 2] = UInt8(min(max((l.2 + (r.2 - l.2) * t).rounded(), 0), 255))
                }
            }
        }
        let data = Data(bytes) as CFData
        guard let provider = CGDataProvider(data: data) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
