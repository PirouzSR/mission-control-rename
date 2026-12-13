import AppKit
import QuartzCore

/// Drives everything while the feature is enabled: watches for Mission Control, maps the
/// Spaces bar to window-server Spaces, positions overlay labels every frame, and handles
/// double-click renaming.
final class RenameController: NSObject, EventTapDelegate {
    private let poller = MissionControlPoller()
    private let store: NameStore
    private let eventTap = EventTap()
    private let editor = RenameEditor()

    private var overlays: [CGDirectDisplayID: OverlayWindow] = [:]
    /// Live recordings of expanded Spaces bars (see BarCapture), and the patches built from them.
    private var captures: [CGDirectDisplayID: BarCapture] = [:]
    private var debugPatchState: [String: Bool] = [:]
    private var frameParity = false
    private var capturedPatches: [String: (sequence: Int, edges: BarCapture.Edges, image: CGImage)] = [:]
    private var displayLink: CADisplayLink?
    private var running = false

    // MARK: Session state (one Mission Control showing)

    private enum Phase { case idle, open }
    private var phase: Phase = .idle
    private var openTime: CFTimeInterval = 0
    private var sessionGeneration = -1
    private var openedExpanded: Set<CGDirectDisplayID> = []
    private var mcDisplays: [MissionControlDisplay] = []
    private var spaces: [DisplaySpaces] = []
    private var collapsedBar: [CGDirectDisplayID: (top: CGFloat, height: CGFloat, anchors: [CGFloat])] = [:]
    private var expandStart: [CGDirectDisplayID: CFTimeInterval] = [:]
    private var tileAssignment: [CGDirectDisplayID: [CGWindowID]] = [:]
    /// Last sampled tile frames, to tell when the expanded bar is in motion.
    private var lastTileFrames: [CGWindowID: CGRect] = [:]
    private var lastBarHeights: [CGDirectDisplayID: CGFloat] = [:]
    private var lastTileSampleTime: CFTimeInterval = 0
    private var lastMotionTime: CFTimeInterval = 0
    /// Last time something moved far enough that stale labels would visibly be off.
    private var lastLargeMotionTime: CFTimeInterval = 0

    /// While Mission Control animates its Spaces bar (expanding, collapsing, reordering)
    /// the window server stops presenting our window, so anything we show would be left
    /// behind as a frozen ghost. We therefore step aside — hiding every label *before* the
    /// event that starts such a transition reaches Mission Control — and come back once the
    /// bar has settled.
    private var concealed = false
    private var concealedAt: CFTimeInterval = 0
    private var revealedAt: CFTimeInterval = 0
    private var pointerWasInBarZone: Bool?
    private var isDragging = false
    /// The collapsed labels' current slide (open or close), run by the render server.
    private var collapsedSlide: CAAnimation?

    /// Labels that can be double-clicked this frame: target id → (hit rect, placement).
    private var hitTargets: [String: (rect: CGRect, placement: LabelPlacement, key: String, nativeTitle: String)] = [:]
    /// The native "Desktop N" title of the label being edited.
    private var editingNativeTitle: String?

    init(store: NameStore) {
        self.store = store
        super.init()
        eventTap.delegate = self
        editor.onEnd = { [weak self] key, text, reason in
            self?.finishEditing(key: key, text: text, reason: reason)
        }
    }

    // MARK: - Lifecycle

    func start() {
        guard !running else { return }
        running = true
        let installed = eventTap.install()
        Debug.log("event tap installed: \(installed)")
        spaces = SkyLight.displaySpaces()
        store.purgeUnknown(currentLayout: spaces)
        store.reconcile(with: spaces)

        poller.onOpen = { [weak self] in self?.missionControlOpened() }
        poller.onClose = { [weak self] in self?.frameTick(nil) }
        poller.onSpacesChanged = { [weak self] layout in
            guard let self, self.running else { return }
            self.spaces = layout
            self.store.reconcile(with: layout)
        }
        poller.start()

        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(spacesChanged), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(processLaunched(_:)), name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    func stop() {
        guard running else { return }
        running = false
        if editor.isEditing { editor.end(.commit) }
        endSession()
        poller.stop()
        eventTap.uninstall()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
        overlays.values.forEach { $0.orderOut(nil); $0.clear() }
        overlays.removeAll()
    }

    /// Call when Accessibility permission may have just been granted.
    func permissionsChanged() {
        guard running else { return }
        eventTap.install()
        poller.requestProcessRefresh()
    }

    @objc private func spacesChanged() {
        poller.requestSpacesRefresh()
    }

    @objc private func processLaunched(_ note: Notification) {
        if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
           app.bundleIdentifier == "com.apple.WindowManager" {
            poller.requestProcessRefresh()
        }
    }

    @objc private func screensChanged() {
        for (id, window) in overlays where !window.fitToDisplay() {
            window.orderOut(nil)
            overlays.removeValue(forKey: id)
        }
    }

    // MARK: - Session

    private func missionControlOpened() {
        guard running, poller.snapshot.openGeneration != sessionGeneration else { return }
        beginSession()
    }

    private func beginSession() {
        let snapshot = poller.snapshot
        Debug.log("session begin")
        phase = .open
        sessionGeneration = snapshot.openGeneration
        // WindowManager's accessibility tree appears ~75 ms before the bar becomes visible;
        // the poller noticed it somewhere inside its last polling interval.
        openTime = snapshot.openDetectedAt - Metrics.detectionLatency
        openedExpanded = []
        expandStart = [:]
        collapsedBar = [:]
        tileAssignment = [:]
        lastTileFrames = [:]
        lastBarHeights = [:]
        lastTileSampleTime = 0
        lastMotionTime = 0
        lastLargeMotionTime = 0
        concealed = false
        for window in overlays.values { window.setContentOpacity(1) }
        mcDisplays = snapshot.displays
        let pointer = CGEvent(source: nil)?.location
        pointerWasInBarZone = pointer.map { pointerInBarZone($0) }
        // With the pointer at the top of the screen Mission Control opens straight into the
        // expanded bar, animating thumbnails we cannot follow; show up once they've landed.
        let opensExpanded = !snapshot.tiles.isEmpty || pointer.map { point in
            mcDisplays.contains { $0.frame.contains(point) && point.y - $0.frame.minY <= Metrics.expandTriggerHeight }
        } ?? false
        if opensExpanded { setConcealed(true) }
        let latest = poller.spaces
        if !latest.isEmpty { spaces = latest }
        eventTap.setEnabled(true)
        setCollapsedSlide(makeOpenSlide())

        if displayLink == nil, let screen = NSScreen.main ?? NSScreen.screens.first {
            let link = screen.displayLink(target: self, selector: #selector(frameTick(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
        frameTick(nil)
    }

    private func endSession() {
        if phase != .idle { Debug.log("session end") }
        phase = .idle
        displayLink?.invalidate()
        displayLink = nil
        eventTap.setEnabled(editor.isEditing)
        hitTargets = [:]
        collapsedSlide = nil
        concealed = false
        captures.values.forEach { $0.stop() }
        captures.removeAll()
        capturedPatches.removeAll()
        for window in overlays.values {
            window.setCollapsedSlide(nil)
            window.setContentOpacity(1)
            window.clear()
            window.orderOut(nil)
        }
    }


    @objc private func frameTick(_ link: CADisplayLink?) {
        guard running else { return }
        let clock = CACurrentMediaTime()
        // Animations are evaluated for the moment this frame actually reaches the screen,
        // so our labels move in lockstep with Mission Control's own (server-side) animation.
        let now = max(link?.targetTimestamp ?? clock + 1.0 / 120.0, clock) + Metrics.presentationLatency
        let snapshot = poller.snapshot

        if phase == .idle { return }
        if snapshot.openGeneration != sessionGeneration {
            // Closed and reopened (possibly between two frames): start over.
            beginSession()
            return
        }
        if snapshot.isActive == false {
            // Mission Control is closing. During its closing transition the window server
            // keeps showing a frozen copy of our window (neither drawing, animations nor
            // window moves get through), so labels left up would linger as ghosts while the
            // bar slides away. Leave the stage before that freeze begins.
            eventTap.flushPendingClick()
            if editor.isEditing { editor.end(.commit) }
            endSession()
            return
        }

        if phase == .open, !snapshot.displays.isEmpty { mcDisplays = snapshot.displays }
        let allTiles = snapshot.tiles
        trackMotion(snapshot)
        updateConcealment(clock: clock)
        applyContentOpacity(clock: clock)

        var perDisplay: [CGDirectDisplayID: [LabelPlacement]] = [:]
        var targets: [String: (rect: CGRect, placement: LabelPlacement, key: String, nativeTitle: String)] = [:]
        for display in mcDisplays {
            let tiles = allTiles.filter { owner(of: $0) == display.displayID }
            let placements = layout(display: display, tiles: tiles, now: now, targets: &targets)
            perDisplay[display.displayID] = placements
        }
        hitTargets = phase == .open && !concealed ? targets : [:]

        for (displayID, placements) in perDisplay {
            let window = overlay(for: displayID)
            window?.apply(placements)
            if let window, !window.isVisible { window.orderFrontRegardless() }
        }
        for (id, window) in overlays where perDisplay[id] == nil { window.clear() }

    }

    /// Notes when the expanded bar's thumbnails (or the bar itself) last moved.
    private func trackMotion(_ snapshot: MissionControlSnapshot) {
        guard snapshot.sampleTime != lastTileSampleTime else { return }
        lastTileSampleTime = snapshot.sampleTime
        let frames = Dictionary(snapshot.tiles.map { ($0.windowID, $0.frame) }, uniquingKeysWith: { a, _ in a })
        let setChanged = Set(frames.keys) != Set(lastTileFrames.keys)
        var moved = setChanged
        var delta: CGFloat = 0
        if !moved {
            for (id, frame) in frames {
                guard let old = lastTileFrames[id] else { moved = true; break }
                delta = max(delta, abs(old.minX - frame.minX), abs(old.minY - frame.minY),
                            abs(old.width - frame.width), abs(old.height - frame.height))
            }
            if delta > 0.5 { moved = true }
        }
        let heights = Dictionary(snapshot.displays.map { ($0.displayID, $0.barFrame.height) }, uniquingKeysWith: { a, _ in a })
        var barChanged = false
        for (id, height) in heights where lastBarHeights[id].map({ abs($0 - height) > 0.5 }) ?? false {
            barChanged = true
        }
        moved = moved || barChanged
        lastTileFrames = frames
        lastBarHeights = heights
        if moved {
            if Debug.enabled, snapshot.sampleTime - lastMotionTime > 0.2 {
                Debug.log("motion starts d=\(delta): " + snapshot.tiles.map { "\($0.windowID)@\(Int($0.frame.minX)),\(Int($0.frame.minY)),\(Int($0.frame.width))" }.joined(separator: " ") + " bars=\(heights)")
            }
            lastMotionTime = snapshot.sampleTime
            if setChanged || barChanged || delta > Metrics.largeMotion { lastLargeMotionTime = snapshot.sampleTime }
        }
    }

    private func updateConcealment(clock: CFTimeInterval) {
        let settled = clock - lastMotionTime >= Metrics.settleTime
        if concealed {
            // Back once nothing has moved for a moment (or nothing started moving at all).
            if settled, !isDragging, clock - concealedAt >= Metrics.minimumConcealTime { setConcealed(false, clock: clock) }
        } else if clock - lastLargeMotionTime < Metrics.settleTime, lastLargeMotionTime > revealedAt {
            // A transition we did not see coming (keyboard, drag, a window being dropped).
            // Too late to avoid a brief ghost, but leave as soon as frames get through.
            Debug.log("unexpected motion")
            setConcealed(true, clock: clock)
        }
    }

    private func setConcealed(_ value: Bool, clock: CFTimeInterval = CACurrentMediaTime()) {
        guard value != concealed else { return }
        concealed = value
        if value {
            concealedAt = clock
            hitTargets = [:]
        } else {
            revealedAt = clock
        }
        Debug.log(value ? "conceal" : "reveal")
        applyContentOpacity(clock: clock)
        if value { CATransaction.flush() }
    }

    /// Labels are hidden outright while concealed and eased back in after a reveal.
    private func applyContentOpacity(clock: CFTimeInterval) {
        var opacity: Float = 1
        let sinceReveal = clock - revealedAt
        if concealed {
            opacity = 0
        } else if sinceReveal < Metrics.revealFade {
            let t = max(0, sinceReveal / Metrics.revealFade)
            opacity = Float(1 - pow(1 - t, 3))
        } else if phase == .open, frameParity {
            // After a Mission Control transition the window server presents this window's
            // updates unreliably: one can be dropped, and if nothing follows, the screen keeps
            // the stale frame (a label half faded in, a rename that never shows up). Every
            // frame is therefore a real change: the opacity alternates imperceptibly.
            opacity = 0.998
        }
        frameParity.toggle()
        for window in overlays.values { window.setContentOpacity(opacity) }
    }

    /// Whether `point` is where a collapsed Spaces bar starts to expand.
    private func pointerInBarZone(_ point: CGPoint) -> Bool {
        for display in mcDisplays where display.frame.contains(point) {
            guard display.barFrame.height > 0, display.barFrame.height < 120 else { return false }
            return point.y - display.frame.minY <= Metrics.expandTriggerHeight
        }
        return false
    }

    /// The display whose Spaces bar a thumbnail belongs to. The expanded bar scrolls (for
    /// example when the pointer comes up near a screen edge), which can push thumbnails
    /// partly or entirely off their display, so they are matched to the nearest desktop
    /// button (Accessibility reports the buttons where the thumbnails are) rather than by
    /// which screen they are on.
    private func owner(of tile: TileWindow) -> CGDirectDisplayID? {
        var best: (id: CGDirectDisplayID, distance: CGFloat)?
        for display in mcDisplays {
            guard tile.frame.maxY >= display.frame.minY, tile.frame.minY <= display.frame.maxY else { continue }
            for button in display.buttons {
                let distance = abs(button.anchor.x - tile.frame.midX)
                if distance < (best?.distance ?? .greatestFiniteMagnitude) { best = (display.displayID, distance) }
            }
        }
        if let best, best.distance <= tile.frame.width { return best.id }
        // No usable button positions: fall back to the screen the thumbnail is on.
        return mcDisplays.first { $0.frame.contains(CGPoint(x: tile.frame.midX, y: max(tile.frame.midY, $0.frame.minY + 1))) }?.displayID
    }

    private func startCapture(for display: MissionControlDisplay) {
        guard BarCapture.isAvailable else { return }
        let capture = captures[display.displayID] ?? BarCapture()
        captures[display.displayID] = capture
        capture.start(displayID: display.displayID, displayFrame: display.frame, height: Metrics.captureHeight)
    }

    /// The in-painted background for an expanded label's patch. Rebuilt only when the
    /// background at its edges actually changes: redrawing our own window makes the capture
    /// deliver new frames, and rebuilding on every one of them would feed back into itself.
    private func capturedPatch(key: String, displayID: CGDirectDisplayID, rect: CGRect) -> (image: CGImage, rect: CGRect)? {
        guard let frame = captures[displayID]?.latest else { return nil }
        let cached = capturedPatches[key]
        if let cached, cached.sequence == frame.sequence { return (cached.image, cached.edges.rect) }
        guard let edges = BarCapture.edges(of: rect, in: frame) else { return nil }
        if let cached, cached.edges.matches(edges) {
            capturedPatches[key] = (frame.sequence, cached.edges, cached.image)
            return (cached.image, cached.edges.rect)
        }
        guard let image = BarCapture.render(edges) else { return nil }
        capturedPatches[key] = (frame.sequence, edges, image)
        return (image, edges.rect)
    }

    private func overlay(for displayID: CGDirectDisplayID) -> OverlayWindow? {
        if let existing = overlays[displayID] { return existing }
        let window = OverlayWindow(displayID: displayID)
        guard window.fitToDisplay() else { return nil }
        overlays[displayID] = window
        if let collapsedSlide { window.setCollapsedSlide(collapsedSlide) }
        if concealed { window.setContentOpacity(0) }
        return window
    }

    private func spaces(for display: MissionControlDisplay) -> DisplaySpaces? {
        if let identifier = SkyLight.identifier(for: display.displayID),
           let match = spaces.first(where: { $0.displayIdentifier.caseInsensitiveCompare(identifier) == .orderedSame }) {
            return match
        }
        // "Displays have separate Spaces" off: a single shared list.
        if spaces.count == 1 { return spaces[0] }
        return nil
    }

    // MARK: - Layout

    private func layout(display: MissionControlDisplay, tiles: [TileWindow], now: CFTimeInterval,
                        targets: inout [String: (rect: CGRect, placement: LabelPlacement, key: String, nativeTitle: String)]) -> [LabelPlacement] {
        let id = display.displayID
        let buttons = display.buttons
        guard !buttons.isEmpty, let displaySpaces = spaces(for: display),
              displaySpaces.spaces.count == buttons.count else {
            Debug.log("layout skipped: buttons=\(buttons.count) spaces=\(spaces.map { "\($0.displayIdentifier):\($0.spaces.count)" }) id=\(SkyLight.identifier(for: display.displayID) ?? "nil")")
            return []
        }

        let isCollapsedBar = display.barFrame.height > 0 && display.barFrame.height < 120
        if isCollapsedBar, phase == .open {
            collapsedBar[id] = (display.barFrame.minY, display.barFrame.height, buttons.map(\.anchor.x))
        }

        // Expanded tiles, matched to buttons.
        let expanded = !tiles.isEmpty
        if expanded { startCapture(for: display) }
        if expanded {
            if expandStart[id] == nil {
                expandStart[id] = now
                if collapsedBar[id] == nil { openedExpanded.insert(id) }
            }
        }
        let tileForButton = assignTiles(tiles, buttons: buttons, displayID: id)

        let collapsedOffset = collapsedVerticalOffset(now: now)
        let crossfade: Double
        if let start = expandStart[id], !openedExpanded.contains(id) {
            crossfade = min(1, (now - start) / Metrics.expandCrossfade)
        } else {
            crossfade = expanded || openedExpanded.contains(id) ? 1 : 0
        }

        var placements: [LabelPlacement] = []
        let currentIndex = displaySpaces.spaces.firstIndex { $0.managedID == displaySpaces.currentSpaceID }

        for (index, space) in displaySpaces.spaces.enumerated() where space.isDesktop {
            let key = displaySpaces.storageKey(for: space)
            let nativeTitle = buttons[index].title
            let custom = store.name(forKey: key)
            let isEditingThis = editor.editingKey == key
            let targetID = "\(id)#\(key)"

            // Collapsed label.
            if let bar = collapsedBar[id], index < bar.anchors.count, crossfade < 1 {
                let centerX = bar.anchors[index] + Metrics.collapsedCenterOffset
                // Resting position; the slide itself is a render-server animation on the group.
                let baseline = bar.top + bar.height - Metrics.collapsedBaselineAboveBarBottom
                let neighbourGap = neighbourSpacing(bar.anchors, index)
                let maxWidth = max(40, neighbourGap - Metrics.collapsedMinimumGap)
                let opacity = Float(1 - crossfade)
                let isCurrent = index == currentIndex
                let animating = abs(collapsedOffset) > 0.01
                let placement = makePlacement(key: key, mode: .collapsed, displayID: id, nativeTitle: nativeTitle,
                                              text: custom ?? nativeTitle, centerX: centerX, baseline: baseline,
                                              scale: Metrics.collapsedScale, maxWidth: maxWidth, isCurrent: isCurrent,
                                              barBottom: bar.top + bar.height, animating: animating,
                                              opacity: opacity, hideText: isEditingThis)
                if custom != nil || isEditingThis { placements.append(placement) }
                if crossfade == 0, !animating {
                    targets[targetID] = (hitRect(for: placement, nativeTitle: nativeTitle), placement, key, nativeTitle)
                }
                if isEditingThis, crossfade < 0.5 { editor.reposition(placement) }
            }

            // Expanded label.
            if expanded, let tile = tileForButton[index] {
                let centerX = tile.frame.midX + Metrics.tileCenterOffset
                let baseline = tile.frame.maxY - Metrics.tileBaselineAboveTileBottom
                let maxWidth = tile.frame.width - 2 * Metrics.tileTextInset
                let opacity = Float(crossfade)
                var placement = makePlacement(key: key, mode: .expanded, displayID: id, nativeTitle: nativeTitle,
                                              text: custom ?? nativeTitle, centerX: centerX, baseline: baseline,
                                              scale: 1, maxWidth: maxWidth, isCurrent: false, barBottom: nil,
                                              animating: false, opacity: opacity, hideText: isEditingThis)
                // macOS doesn't composite live backdrops while the bar is expanded, so the
                // native label is erased with a patch built from a live recording instead.
                // Without one (no Screen Recording permission yet), the label stays native.
                let capturedOpt = capturedPatch(key: key, displayID: id, rect: placement.patchRect)
                if Debug.enabled, custom != nil || isEditingThis {
                    let msg = "patch \(key.prefix(4)) \(capturedOpt == nil ? "MISSING" : "ok") rect=\(placement.patchRect) frame=\(captures[id]?.latest.map { "\($0.rect)" } ?? "none")"
                    if debugPatchState[key] != (capturedOpt == nil) { debugPatchState[key] = capturedOpt == nil; Debug.log(msg) }
                }
                guard let captured = capturedOpt else { continue }
                placement.patchImage = captured.image
                placement.patchImageRect = captured.rect
                if custom != nil || isEditingThis { placements.append(placement) }
                if crossfade >= 1, phase == .open {
                    targets[targetID] = (hitRect(for: placement, nativeTitle: nativeTitle), placement, key, nativeTitle)
                }
                if isEditingThis, crossfade >= 0.5 { editor.reposition(placement) }
            }
        }
        return placements
    }

    private func neighbourSpacing(_ anchors: [CGFloat], _ index: Int) -> CGFloat {
        var spacing = CGFloat.greatestFiniteMagnitude
        if index > 0 { spacing = min(spacing, anchors[index] - anchors[index - 1]) }
        if index + 1 < anchors.count { spacing = min(spacing, anchors[index + 1] - anchors[index]) }
        return spacing == .greatestFiniteMagnitude ? 200 : spacing
    }

    private func makePlacement(key: String, mode: LabelPlacement.Mode, displayID: CGDirectDisplayID, nativeTitle: String,
                               text: String, centerX: CGFloat, baseline: CGFloat, scale: CGFloat, maxWidth: CGFloat,
                               isCurrent: Bool, barBottom: CGFloat?, animating: Bool, opacity: Float, hideText: Bool) -> LabelPlacement {
        // Patch covers the native glyphs (or the native pill for the current desktop).
        let nativeWidth = LabelTypography.width(nativeTitle) * scale
        var patch: CGRect
        var pill: CGRect?
        if isCurrent, mode == .collapsed, let barBottom {
            let pillCenter = centerX - Metrics.collapsedCenterOffset + Metrics.pillCenterOffset
            let top = barBottom - Metrics.pillTopAboveBarBottom
            let nativePill = CGRect(x: pillCenter - (nativeWidth + 2 * Metrics.pillHorizontalPadding) / 2, y: top,
                                    width: nativeWidth + 2 * Metrics.pillHorizontalPadding, height: Metrics.pillHeight)
            let line = LabelTypography.fittedLine(text, scale: scale, maxWidth: maxWidth)
            let ownWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) * scale
            let ownPill = CGRect(x: pillCenter - (ownWidth + 2 * Metrics.pillHorizontalPadding) / 2, y: top,
                                 width: ownWidth + 2 * Metrics.pillHorizontalPadding, height: Metrics.pillHeight)
            pill = ownPill
            // Rebuild the plain background under both pills; ours is then drawn on top.
            patch = nativePill.union(ownPill).insetBy(dx: -1.5, dy: -1.5)
        } else {
            let ink = LabelTypography.inkBounds(nativeTitle)
            let left = centerX - nativeWidth / 2
            patch = CGRect(x: left + ink.minX * scale, y: baseline - ink.maxY * scale,
                           width: ink.width * scale, height: ink.height * scale)
            let motion = animating ? Metrics.patchMotionMarginY : 0
            // In the expanded bar the label sits just under the thumbnail (and the current
            // desktop's blue outline), so the patch must not reach up into it.
            let top = (mode == .expanded ? Metrics.patchMarginTopExpanded : Metrics.patchMarginY) + motion
            let bottom = Metrics.patchMarginY + motion
            patch = CGRect(x: patch.minX - Metrics.patchMarginX, y: patch.minY - top,
                           width: patch.width + 2 * Metrics.patchMarginX, height: patch.height + top + bottom)
        }
        return LabelPlacement(key: key, mode: mode, displayID: displayID, text: text, centerX: centerX, baselineY: baseline,
                              scale: scale, maxWidth: maxWidth, patchRect: patch, pillRect: pill, opacity: opacity,
                              hideText: hideText)
    }

    private func hitRect(for placement: LabelPlacement, nativeTitle: String) -> CGRect {
        let line = LabelTypography.fittedLine(placement.text, scale: placement.scale, maxWidth: placement.maxWidth)
        let width = max(CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)), LabelTypography.width(nativeTitle)) * placement.scale
        let height = 15 * placement.scale
        return CGRect(x: placement.centerX - width / 2 - 4, y: placement.baselineY - height + 2,
                      width: width + 8, height: height + 4)
    }

    /// Vertical offset of the collapsed bar's labels relative to their resting place
    /// (the model the slide animations are built from).
    private func collapsedVerticalOffset(now: CFTimeInterval) -> CGFloat {
        let offset = Self.openOffset(at: now - openTime)
        return abs(offset) < 0.25 ? 0 : offset
    }

    private static func openOffset(at t: CFTimeInterval) -> CGFloat {
        let offset = Metrics.openReferenceOffset * CGFloat(exp(-(t - Metrics.openReferenceDelay) / Metrics.openTimeConstant))
        return max(offset, -400)
    }

    private func setCollapsedSlide(_ animation: CAAnimation) {
        collapsedSlide = animation
        for window in overlays.values { window.setCollapsedSlide(animation) }
    }

    /// The collapsed bar slides down into place with an exponential ease-out.
    private func makeOpenSlide() -> CAAnimation {
        let step = 1.0 / 240.0
        let duration = 0.6
        let values = stride(from: 0.0, through: duration, by: step).map { Self.openOffset(at: $0) } + [0]
        let animation = CAKeyframeAnimation(keyPath: "transform.translation.y")
        animation.values = values
        animation.calculationMode = .linear
        animation.duration = step * Double(values.count - 1)
        animation.beginTime = openTime
        animation.fillMode = .both
        animation.isRemovedOnCompletion = false
        return animation
    }

    /// Matches tile windows to Spaces bar buttons. Tiles are ordered left to right like the
    /// buttons; while a desktop is being dragged the previous assignment is kept.
    private func assignTiles(_ tiles: [TileWindow], buttons: [SpacesBarButton], displayID: CGDirectDisplayID) -> [Int: TileWindow] {
        guard !tiles.isEmpty else {
            tileAssignment[displayID] = nil
            return [:]
        }
        let byID = Dictionary(tiles.map { ($0.windowID, $0) }, uniquingKeysWith: { a, _ in a })
        if isDragging, let previous = tileAssignment[displayID], previous.count == buttons.count,
           previous.allSatisfy({ byID[$0] != nil }) {
            var result: [Int: TileWindow] = [:]
            for (i, wid) in previous.enumerated() { result[i] = byID[wid] }
            return result
        }
        guard tiles.count == buttons.count else { return [:] }
        let sorted = tiles.sorted { $0.frame.midX < $1.frame.midX }
        tileAssignment[displayID] = sorted.map(\.windowID)
        var result: [Int: TileWindow] = [:]
        for (i, tile) in sorted.enumerated() { result[i] = tile }
        return result
    }

    // MARK: - EventTapDelegate

    func labelTarget(at point: CGPoint) -> String? {
        guard phase == .open else { return nil }
        let hit = hitTargets.first { $0.value.rect.contains(point) }?.key
        if Debug.enabled, hit == nil {
            Debug.log("no label at \(point): concealed=\(concealed) targets=\(hitTargets.values.map { "\($0.nativeTitle)@\(Int($0.rect.minX))-\(Int($0.rect.maxX)),\(Int($0.rect.minY))-\(Int($0.rect.maxY))" }.sorted())")
        }
        return hit
    }

    var isEditing: Bool { editor.isEditing }

    func editorContains(_ point: CGPoint) -> Bool {
        editor.globalFrame?.contains(point) ?? false
    }

    func beginEditing(target: String) {
        guard let entry = hitTargets[target] else { return }
        let current = store.name(forKey: entry.key) ?? entry.nativeTitle
        editingNativeTitle = entry.nativeTitle
        Debug.log("editing begins")
        editor.begin(key: entry.key, text: current, placement: entry.placement)
        frameTick(nil)
    }

    func commitEditing() {
        editor.end(.commit)
    }

    func handleEditingKey(_ event: NSEvent) -> Bool {
        editor.handleKeyEvent(event)
    }

    func mouseDragStateChanged(isDragging: Bool) {
        self.isDragging = isDragging
    }

    func mousePassedThrough(at point: CGPoint) {
        // Clicks in the Spaces bar add, remove or start dragging desktops: all animated.
        guard phase == .open, !concealed else { return }
        if mcDisplays.contains(where: { $0.frame.contains(point) && point.y <= $0.barFrame.maxY + 8 }) {
            setConcealed(true)
        }
    }

    func pointerMoved(to point: CGPoint) {
        guard phase == .open else { return }
        // Only the moment of crossing matters: resting inside the zone changes nothing.
        let inside = pointerInBarZone(point)
        defer { pointerWasInBarZone = inside }
        // Once expanded, the bar stays expanded for the rest of the session, so only
        // entering the zone of a collapsed bar starts a transition.
        if pointerWasInBarZone == false, inside, !concealed {
            if editor.isEditing { editor.end(.commit) }
            setConcealed(true)
            // The bar is about to expand: get the recording going so it's ready when it lands.
            if let display = mcDisplays.first(where: { $0.frame.contains(point) }) { startCapture(for: display) }
        }
    }

    private func finishEditing(key: String, text: String, reason: RenameEditor.EndReason) {
        if reason == .commit {
            // Typing the default title (or nothing) restores the native label.
            let native = editingNativeTitle
            let cleaned = NameStore.sanitize(text)
            store.setName(cleaned == native ? nil : cleaned, forKey: key)
        }
        editingNativeTitle = nil
        if phase == .idle { eventTap.setEnabled(false) }
        frameTick(nil)
    }
}
