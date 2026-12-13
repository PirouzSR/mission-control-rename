import AppKit
import CoreGraphics

/// What the event tap needs from the rest of the app. All calls happen on the main thread.
protocol EventTapDelegate: AnyObject {
    /// The renamable label under `point` (global top-left coordinates), if any.
    func labelTarget(at point: CGPoint) -> String?
    var isEditing: Bool { get }
    func editorContains(_ point: CGPoint) -> Bool
    func beginEditing(target: String)
    func commitEditing()
    func handleEditingKey(_ event: NSEvent) -> Bool
    func mouseDragStateChanged(isDragging: Bool)
    /// Called synchronously, before the event reaches Mission Control.
    func pointerMoved(to point: CGPoint)
    /// A mouse-down is about to reach Mission Control (called before it does).
    func mousePassedThrough(at point: CGPoint)
}

/// An active session event tap, enabled only while Mission Control is showing.
///
/// Mission Control switches desktops on a single click, so a double-click on a label never
/// reaches a second click natively. To make double-click-to-rename possible, a click on a
/// label is held back for the double-click interval: a second click starts editing; anything
/// else (timeout, drag, moving away, clicking elsewhere) replays the original click unchanged.
final class EventTap {
    weak var delegate: EventTapDelegate?

    /// Marks events we post ourselves so the tap lets them through.
    private static let replayMarker: Int64 = 0x4D43_524E // "MCRN"

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private(set) var isEnabled = false

    private enum ClickState {
        case idle
        /// First mouse-down on a label, held back.
        case pressed(target: String, location: CGPoint, down: CGEvent)
        /// First click completed and held back; waiting for a second click.
        case released(target: String, location: CGPoint, down: CGEvent, up: CGEvent, time: CFTimeInterval)
        /// Second click started editing; swallow the rest of that click.
        case swallowingSecondClick
    }

    private var state: ClickState = .idle
    private var replayTimer: Timer?
    private var dragging = false

    private var doubleClickInterval: TimeInterval { min(NSEvent.doubleClickInterval, 0.4) }
    private let dragThreshold: CGFloat = 4
    private let moveAwayThreshold: CGFloat = 8

    /// Creates the tap. Fails (returns false) when Accessibility access is not granted.
    @discardableResult
    func install() -> Bool {
        guard tap == nil else { return true }
        let types: [CGEventType] = [.leftMouseDown, .leftMouseUp, .leftMouseDragged, .mouseMoved,
                                    .rightMouseDown, .keyDown, .keyUp, .flagsChanged]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let tap = Unmanaged<EventTap>.fromOpaque(refcon).takeUnretainedValue()
            return tap.handle(type: type, event: event)
        }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                           eventsOfInterest: mask, callback: callback,
                                           userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        tap = port
        source = CFMachPortCreateRunLoopSource(nil, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: false)
        return true
    }

    func uninstall() {
        setEnabled(false)
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
        source = nil
    }

    func setEnabled(_ enabled: Bool) {
        guard let tap else { isEnabled = false; return }
        if !enabled { flushPendingClick() }
        if enabled != isEnabled {
            CGEvent.tapEnable(tap: tap, enable: enabled)
            isEnabled = enabled
        }
    }

    // MARK: - Event handling

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap, isEnabled { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        default: break
        }
        if event.getIntegerValueField(.eventSourceUserData) == EventTap.replayMarker {
            return Unmanaged.passUnretained(event)
        }
        guard let delegate else { return Unmanaged.passUnretained(event) }

        switch type {
        case .keyDown, .keyUp, .flagsChanged:
            guard delegate.isEditing, let nsEvent = NSEvent(cgEvent: event) else { return Unmanaged.passUnretained(event) }
            return delegate.handleEditingKey(nsEvent) ? nil : Unmanaged.passUnretained(event)

        case .leftMouseDown:
            return mouseDown(event, delegate: delegate)

        case .leftMouseDragged:
            delegate.pointerMoved(to: event.location)
            return mouseDragged(event)

        case .leftMouseUp:
            return mouseUp(event)

        case .mouseMoved:
            delegate.pointerMoved(to: event.location)
            if case let .released(_, location, _, _, _) = state, location.distance(to: event.location) > moveAwayThreshold {
                flushPendingClick()
            }
            return Unmanaged.passUnretained(event)

        case .rightMouseDown:
            flushPendingClick()
            if delegate.isEditing, !delegate.editorContains(event.location) { delegate.commitEditing() }
            return Unmanaged.passUnretained(event)

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    private func mouseDown(_ event: CGEvent, delegate: EventTapDelegate) -> Unmanaged<CGEvent>? {
        let location = event.location
        Debug.log("mouseDown \(location) target=\(delegate.labelTarget(at: location) ?? "nil") state=\(state)")

        if delegate.isEditing {
            if delegate.editorContains(location) { return Unmanaged.passUnretained(event) }
            delegate.commitEditing()
            // Fall through: the click still does whatever it would do in Mission Control,
            // unless it is on a label (then it starts a new double-click sequence).
        }

        if case let .released(target, firstLocation, down, up, time) = state {
            let now = CACurrentMediaTime()
            if now - time <= doubleClickInterval,
               firstLocation.distance(to: location) <= moveAwayThreshold,
               delegate.labelTarget(at: location) == target {
                cancelTimer()
                state = .swallowingSecondClick
                delegate.beginEditing(target: target)
                return nil
            }
            // Something else: replay the held click first, then this one, in order.
            cancelTimer()
            state = .idle
            delegate.mousePassedThrough(at: location)
            post(down); post(up)
            if let copy = event.copy() { post(copy) }
            return nil
        }

        if let target = delegate.labelTarget(at: location), let copy = event.copy() {
            state = .pressed(target: target, location: location, down: copy)
            return nil
        }
        delegate.mousePassedThrough(at: location)
        return Unmanaged.passUnretained(event)
    }

    private func mouseDragged(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        switch state {
        case let .pressed(_, location, down):
            if location.distance(to: event.location) > dragThreshold {
                // It's a drag (e.g. reordering desktops): hand the gesture back to Mission Control.
                state = .idle
                delegate?.mousePassedThrough(at: location)
                post(down)
                setDragging(true)
                return Unmanaged.passUnretained(event)
            }
            return nil
        case .swallowingSecondClick:
            return nil
        default:
            setDragging(true)
            return Unmanaged.passUnretained(event)
        }
    }

    private func mouseUp(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        setDragging(false)
        switch state {
        case let .pressed(target, location, down):
            guard let up = event.copy() else { state = .idle; post(down); return Unmanaged.passUnretained(event) }
            state = .released(target: target, location: location, down: down, up: up, time: CACurrentMediaTime())
            scheduleTimer()
            return nil
        case .swallowingSecondClick:
            state = .idle
            return nil
        default:
            return Unmanaged.passUnretained(event)
        }
    }

    /// Replays any held-back click immediately.
    func flushPendingClick() {
        cancelTimer()
        switch state {
        case let .pressed(_, _, down):
            state = .idle
            post(down)
        case let .released(_, _, down, up, _):
            state = .idle
            post(down); post(up)
        case .swallowingSecondClick, .idle:
            state = .idle
        }
    }

    private func scheduleTimer() {
        cancelTimer()
        let timer = Timer(timeInterval: doubleClickInterval, repeats: false) { [weak self] _ in
            self?.flushPendingClick()
        }
        RunLoop.main.add(timer, forMode: .common)
        replayTimer = timer
    }

    private func cancelTimer() {
        replayTimer?.invalidate()
        replayTimer = nil
    }

    private func setDragging(_ value: Bool) {
        guard value != dragging else { return }
        dragging = value
        delegate?.mouseDragStateChanged(isDragging: value)
    }

    private func post(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: EventTap.replayMarker)
        event.post(tap: .cgSessionEventTap)
    }
}

extension CGPoint {
    func distance(to other: CGPoint) -> CGFloat {
        hypot(x - other.x, y - other.y)
    }
}
