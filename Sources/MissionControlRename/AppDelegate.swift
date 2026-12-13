import AppKit
import ApplicationServices

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = NameStore()
    private var controller: RenameController?
    private var statusMenu: StatusMenuController?
    private var trustTimer: Timer?
    private var activity: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Mission Control has to be followed frame by frame; never let App Nap throttle us.
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "Following Mission Control")

        let menu = StatusMenuController()
        menu.isAccessibilityTrusted = { AXIsProcessTrusted() }
        menu.requestAccessibility = { [weak self] in self?.promptForAccessibility(openSettings: true) }
        menu.onEnabledChanged = { [weak self] enabled in self?.applyEnabled(enabled) }
        statusMenu = menu

        controller = RenameController(store: store)

        if AXIsProcessTrusted() {
            applyEnabled(StatusMenuController.isEnabled)
            requestScreenRecordingOnce()
        } else {
            promptForAccessibility(openSettings: false)
            waitForTrust()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller?.stop()
    }

    private func applyEnabled(_ enabled: Bool) {
        guard AXIsProcessTrusted() else {
            if enabled { waitForTrust() }
            return
        }
        if enabled { controller?.start() } else { controller?.stop() }
    }

    private func promptForAccessibility(openSettings: Bool) {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(options), openSettings,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        waitForTrust()
    }

    /// Screen Recording lets names under the expanded bar's thumbnails cover the originals
    /// (see BarCapture). Ask once, after Accessibility, so the two prompts don't collide.
    private func requestScreenRecordingOnce() {
        let key = "AskedForScreenRecording"
        guard !BarCapture.isAvailable, !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        CGRequestScreenCaptureAccess()
    }

    private func waitForTrust() {
        guard trustTimer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] timer in
            guard AXIsProcessTrusted() else { return }
            timer.invalidate()
            self?.trustTimer = nil
            self?.statusMenu?.refresh()
            self?.controller?.permissionsChanged()
            self?.applyEnabled(StatusMenuController.isEnabled)
            self?.requestScreenRecordingOnce()
        }
        RunLoop.main.add(timer, forMode: .common)
        trustTimer = timer
    }
}
