import AppKit
import Darwin
import ApplicationServices

/// One "Desktop N" (or full-screen app) entry in the Spaces bar, as exposed by
/// WindowManager's accessibility tree. Coordinates are global, top-left origin.
struct SpacesBarButton: Equatable {
    let title: String
    /// AX position of the button. In the collapsed bar `x` is the label's center;
    /// in the expanded bar the point is the center of the desktop's tile.
    let anchor: CGPoint
    let size: CGSize
}

/// Mission Control's state on one display.
struct MissionControlDisplay: Equatable {
    let displayID: CGDirectDisplayID
    /// Frame of the `mc.display` group (the whole display), global top-left coordinates.
    let frame: CGRect
    /// Frame of the Spaces bar group. Its height tells collapsed (~72) from expanded (~164).
    let barFrame: CGRect
    let buttons: [SpacesBarButton]
}

/// A desktop thumbnail tile window shown while the Spaces bar is expanded.
struct TileWindow: Equatable {
    let windowID: CGWindowID
    /// Live on-screen bounds, global top-left coordinates. Updated every frame during animations.
    let frame: CGRect
}

/// Reads Mission Control's on-screen structure. On macOS 26+ Mission Control is drawn by
/// the WindowManager process (`com.apple.WindowManager`), not the Dock.
final class MissionControlReader {
    private static let bundleID = "com.apple.WindowManager"

    private var app: AXUIElement?
    private(set) var pid: pid_t = 0

    init() { refreshProcess() }

    @discardableResult
    func refreshProcess() -> Bool {
        // Looked up in the process table rather than through NSRunningApplication, whose
        // list only updates on the main thread (this runs on the poller's thread).
        guard let found = Self.findWindowManager() else {
            app = nil; pid = 0
            return false
        }
        if found != pid || app == nil {
            pid = found
            let element = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(element, 0.25)
            app = element
        }
        return true
    }

    /// Whether the process we are talking to still exists (WindowManager can be relaunched).
    var isProcessAlive: Bool {
        pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
    }

    private static let executablePath = "/System/Library/CoreServices/WindowManager.app/Contents/MacOS/WindowManager"

    private static func findWindowManager() -> pid_t? {
        let capacity = Int(proc_listallpids(nil, 0)) + 64
        guard capacity > 64 else { return nil }
        var pids = [pid_t](repeating: 0, count: capacity)
        let count = Int(proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.size)))
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let uid = getuid()
        for candidate in pids.prefix(max(0, count)) where candidate > 0 {
            guard proc_pidpath(candidate, &path, UInt32(path.count)) > 0,
                  String(cString: path) == executablePath else { continue }
            // One WindowManager runs per logged-in user; pick ours.
            var info = proc_bsdshortinfo()
            if proc_pidinfo(candidate, PROC_PIDT_SHORTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdshortinfo>.size)) > 0,
               info.pbsi_uid != uid { continue }
            return candidate
        }
        return nil
    }

    /// Cheap check (~25 µs): is Mission Control currently showing? Returns nil when
    /// WindowManager cannot be queried (not running, or accessibility not granted).
    func isMissionControlActive() -> Bool? {
        guard let app else { return nil }
        var count: CFIndex = 0
        let error = AXUIElementGetAttributeValueCount(app, kAXChildrenAttribute as CFString, &count)
        switch error {
        case .success: return count > 0
        default:
            if !isProcessAlive { refreshProcess() }
            return nil
        }
    }

    /// Full snapshot of the Spaces bar on every display Mission Control is showing.
    func readDisplays() -> [MissionControlDisplay] {
        guard let app, let groups = children(of: app) else { return [] }
        var result: [MissionControlDisplay] = []
        for group in groups where identifier(of: group) == "mc.display" {
            guard let displayNumber = attribute(group, "AXDisplayID") as? NSNumber else { continue }
            let displayFrame = frame(of: group) ?? .zero
            guard let bar = children(of: group)?.first(where: { identifier(of: $0) == "mc.spaces" }) else {
                result.append(MissionControlDisplay(displayID: CGDirectDisplayID(displayNumber.uint32Value), frame: displayFrame, barFrame: .zero, buttons: []))
                continue
            }
            let barFrame = frame(of: bar) ?? .zero
            var buttons: [SpacesBarButton] = []
            if let list = children(of: bar)?.first(where: { identifier(of: $0) == "mc.spaces.list" }),
               let items = children(of: list) {
                for item in items {
                    let values = multipleAttributes(item, [kAXTitleAttribute, kAXPositionAttribute, kAXSizeAttribute])
                    var anchor = CGPoint.zero, size = CGSize.zero
                    if let value = values[1], CFGetTypeID(value) == AXValueGetTypeID() { AXValueGetValue(value as! AXValue, .cgPoint, &anchor) }
                    if let value = values[2], CFGetTypeID(value) == AXValueGetTypeID() { AXValueGetValue(value as! AXValue, .cgSize, &size) }
                    buttons.append(SpacesBarButton(title: values[0] as? String ?? "", anchor: anchor, size: size))
                }
            }
            result.append(MissionControlDisplay(displayID: CGDirectDisplayID(displayNumber.uint32Value), frame: displayFrame, barFrame: barFrame, buttons: buttons))
        }
        return result
    }

    /// The expanded bar's desktop tiles: WindowManager windows sized like a bar button.
    /// (Window titles need Screen Recording permission, so tiles are identified by owner
    /// and geometry instead.)
    func readTileWindows(expectedTileSize: CGSize?) -> [TileWindow] {
        guard pid != 0,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        var tiles: [TileWindow] = []
        for info in list {
            guard (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue, layer > 0, layer < 19,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  let number = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value else { continue }
            let target = expectedTileSize ?? CGSize(width: 170, height: 129)
            guard abs(bounds.width - target.width) <= 4, abs(bounds.height - target.height) <= 4 else { continue }
            tiles.append(TileWindow(windowID: number, frame: bounds))
        }
        return tiles
    }

    // MARK: - AX helpers

    private func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private func children(of element: AXUIElement) -> [AXUIElement]? {
        attribute(element, kAXChildrenAttribute) as? [AXUIElement]
    }

    private func identifier(of element: AXUIElement) -> String? {
        attribute(element, kAXIdentifierAttribute) as? String
    }

    private func frame(of element: AXUIElement) -> CGRect? {
        let values = multipleAttributes(element, [kAXPositionAttribute, kAXSizeAttribute])
        guard let p = values[0], let s = values[1],
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &origin)
        AXValueGetValue(s as! AXValue, .cgSize, &size)
        return CGRect(origin: origin, size: size)
    }

    private func multipleAttributes(_ element: AXUIElement, _ names: [String]) -> [AnyObject?] {
        var values: CFArray?
        let error = AXUIElementCopyMultipleAttributeValues(element, names as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &values)
        guard error == .success, let array = values as? [AnyObject], array.count == names.count else {
            return Array(repeating: nil, count: names.count)
        }
        return array.map { value in
            // Missing attributes come back as AXValue errors; treat them as nil.
            if CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetType(value as! AXValue) == .axError { return nil }
            return value
        }
    }
}
