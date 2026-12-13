import AppKit
import QuartzCore

/// Everything the renderer needs to know about Mission Control, as of `sampleTime`.
struct MissionControlSnapshot {
    /// nil while WindowManager cannot be queried.
    var isActive: Bool?
    /// Increments every time Mission Control is seen opening.
    var openGeneration = 0
    /// When the latest open / close was first noticed (`CACurrentMediaTime` clock).
    var openDetectedAt: CFTimeInterval = 0
    var closeDetectedAt: CFTimeInterval = 0
    var displays: [MissionControlDisplay] = []
    var tiles: [TileWindow] = []
    var sampleTime: CFTimeInterval = 0
}

/// Talks to WindowManager and the window server on its own thread.
///
/// Accessibility calls into WindowManager can block for tens of milliseconds while it is busy
/// animating (exactly when we must keep drawing), so nothing here ever runs on the main
/// thread. The renderer just reads the latest snapshot.
final class MissionControlPoller {
    /// Called on the main thread when Mission Control opens.
    var onOpen: (() -> Void)?
    /// Called on the main thread when Mission Control starts closing.
    var onClose: (() -> Void)?
    /// Called on the main thread when the window server's Spaces layout changes.
    var onSpacesChanged: (([DisplaySpaces]) -> Void)?

    private let lock = NSLock()
    private var _snapshot = MissionControlSnapshot()
    private var _spaces: [DisplaySpaces] = []

    /// State owned by one run of the poller thread (a restart gets a fresh one).
    private final class Worker {
        let reader = MissionControlReader()
        var timer: Timer?
        var lastDisplaysRead: CFTimeInterval = 0
        var lastSpacesRead: CFTimeInterval = 0
        var fastUntil: CFTimeInterval = 0
        /// Last time WindowManager answered at all.
        var lastAnswer: CFTimeInterval = 0
        var lastProcessCheck: CFTimeInterval = 0
    }

    private var runToken = 0
    private var running = false
    private var spacesRefreshRequested = true
    private var processRefreshRequested = false

    private static let idleInterval = 1.0 / 60.0
    private static let activeInterval = 1.0 / 120.0

    var snapshot: MissionControlSnapshot {
        lock.lock(); defer { lock.unlock() }
        return _snapshot
    }

    var spaces: [DisplaySpaces] {
        lock.lock(); defer { lock.unlock() }
        return _spaces
    }

    func start() {
        lock.lock()
        guard !running else { lock.unlock(); return }
        running = true
        runToken += 1
        let token = runToken
        spacesRefreshRequested = true
        lock.unlock()
        let thread = Thread { [weak self] in self?.threadMain(token: token) }
        thread.name = "MissionControlPoller"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func stop() {
        lock.lock()
        running = false
        runToken += 1
        _snapshot = MissionControlSnapshot()
        lock.unlock()
    }

    private func isCurrent(_ token: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return token == runToken
    }

    /// Re-read the Spaces layout soon (e.g. after the active Space changed).
    func requestSpacesRefresh() {
        lock.lock(); spacesRefreshRequested = true; lock.unlock()
    }

    /// WindowManager may have restarted, or Accessibility access just changed.
    func requestProcessRefresh() {
        lock.lock(); processRefreshRequested = true; lock.unlock()
    }

    // MARK: - Poller thread

    private func threadMain(token: Int) {
        let worker = Worker()
        schedule(worker, token: token, interval: Self.idleInterval)
        while isCurrent(token) {
            _ = RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.25))
        }
        worker.timer?.invalidate()
        worker.timer = nil
    }

    private func schedule(_ worker: Worker, token: Int, interval: TimeInterval) {
        if let timer = worker.timer, abs(timer.timeInterval - interval) < 0.0001 { return }
        worker.timer?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self, unowned worker] _ in
            self?.poll(worker, token: token)
        }
        timer.tolerance = interval / 10
        RunLoop.current.add(timer, forMode: .default)
        worker.timer = timer
    }

    private func poll(_ worker: Worker, token: Int) {
        guard isCurrent(token) else { return }
        let reader = worker.reader
        lock.lock()
        let wasActive = _snapshot.isActive == true
        let refreshProcess = processRefreshRequested
        processRefreshRequested = false
        var refreshSpaces = spacesRefreshRequested
        spacesRefreshRequested = false
        lock.unlock()

        let now = CACurrentMediaTime()
        if refreshProcess {
            reader.refreshProcess()
        } else if now - worker.lastProcessCheck > 1, !reader.isProcessAlive {
            // WindowManager was relaunched (or isn't up yet): find the new process.
            worker.lastProcessCheck = now
            reader.refreshProcess()
        }
        var active = reader.isMissionControlActive()
        if active != nil {
            worker.lastAnswer = now
        } else if wasActive, now - worker.lastAnswer < 0.5 {
            // WindowManager is momentarily too busy to answer; assume nothing changed.
            active = true
        }
        let isActive = active == true
        let opened = isActive && !wasActive
        let closed = !isActive && wasActive
        if opened { worker.fastUntil = .infinity; refreshSpaces = true }
        if closed { worker.fastUntil = now + 1.0 }

        var displays: [MissionControlDisplay]?
        if isActive, opened || now - worker.lastDisplaysRead > 0.05 {
            let read = reader.readDisplays()
            worker.lastDisplaysRead = now
            if !read.isEmpty { displays = read }
        }

        let fast = isActive || now < worker.fastUntil
        var tiles: [TileWindow] = []
        if fast {
            let size = (displays ?? snapshot.displays).lazy.flatMap(\.buttons).first.map(\.size)
            tiles = reader.readTileWindows(expectedTileSize: size)
        }

        // A desktop was added or removed: the button count no longer matches the known
        // Spaces, so re-read them right away instead of waiting for the next periodic read.
        if let displays, displays.contains(where: { display in
            !spaces.contains { $0.spaces.count == display.buttons.count }
        }) {
            refreshSpaces = true
        }

        var newSpaces: [DisplaySpaces]?
        if refreshSpaces || now - worker.lastSpacesRead > (fast ? 0.25 : 2.0) {
            worker.lastSpacesRead = now
            let fresh = SkyLight.displaySpaces()
            if !fresh.isEmpty, fresh != spaces { newSpaces = fresh }
        }

        lock.lock()
        guard token == runToken else { lock.unlock(); return }
        _snapshot.isActive = active
        if opened {
            _snapshot.openGeneration += 1
            _snapshot.openDetectedAt = now
            _snapshot.displays = []
        }
        if closed { _snapshot.closeDetectedAt = now }
        if let displays { _snapshot.displays = displays }
        _snapshot.tiles = tiles
        _snapshot.sampleTime = now
        if let newSpaces { _spaces = newSpaces }
        lock.unlock()

        if let newSpaces {
            DispatchQueue.main.async { [weak self] in self?.onSpacesChanged?(newSpaces) }
        }
        if opened {
            Debug.log("open detected")
            DispatchQueue.main.async { [weak self] in self?.onOpen?() }
        }
        if closed {
            Debug.log("close detected")
            DispatchQueue.main.async { [weak self] in self?.onClose?() }
        }
        schedule(worker, token: token, interval: fast ? Self.activeInterval : Self.idleInterval)
    }
}
