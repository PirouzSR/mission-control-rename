import Foundation
import QuartzCore

/// Diagnostics, printed only when the `MCR_DEBUG` environment variable is set.
enum Debug {
    static let enabled = ProcessInfo.processInfo.environment["MCR_DEBUG"] != nil

    /// Draws our labels green so they can be told apart from native ones in recordings.
    static let tint = ProcessInfo.processInfo.environment["MCR_TINT"] != nil

    @inline(__always)
    static func log(_ message: @autoclosure () -> String) {
        guard enabled else { return }
        FileHandle.standardError.write(Data((String(format: "%.4f ", CACurrentMediaTime()) + message() + "\n").utf8))
    }
}
