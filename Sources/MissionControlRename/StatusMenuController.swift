import AppKit
import ServiceManagement

/// The one piece of custom UI: a menu bar item with two switches and Quit.
final class StatusMenuController: NSObject, NSMenuDelegate {
    var onEnabledChanged: ((Bool) -> Void)?
    var isAccessibilityTrusted: () -> Bool = { true }
    var requestAccessibility: () -> Void = {}

    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    private let enabledSwitch = NSSwitch()
    private let loginSwitch = NSSwitch()
    private let accessibilityItem = NSMenuItem(title: "Allow Accessibility Access…", action: #selector(openAccessibility), keyEquivalent: "")
    private let accessibilitySeparator = NSMenuItem.separator()
    private let screenRecordingItem = NSMenuItem(title: "Allow Screen Recording…", action: #selector(openScreenRecording), keyEquivalent: "")

    static let enabledDefaultsKey = "Enabled"

    static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: enabledDefaultsKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: enabledDefaultsKey) }
    }

    override init() {
        super.init()
        if let button = statusItem.button {
            let image = NSImage(systemSymbolName: "rectangle.3.group", accessibilityDescription: "Mission Control Rename")
            image?.isTemplate = true
            button.image = image
            button.toolTip = "Mission Control Rename"
        }
        statusItem.autosaveName = "MissionControlRenameStatusItem"

        menu.delegate = self
        menu.autoenablesItems = false
        menu.addItem(switchItem(title: "Rename Desktops", control: enabledSwitch, action: #selector(toggleEnabled(_:))))
        menu.addItem(switchItem(title: "Start at Login", control: loginSwitch, action: #selector(toggleLogin(_:))))
        menu.addItem(accessibilitySeparator)
        accessibilityItem.target = self
        menu.addItem(accessibilityItem)
        screenRecordingItem.target = self
        screenRecordingItem.toolTip = "Needed to show names under the thumbnails when the Spaces bar is expanded."
        menu.addItem(screenRecordingItem)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Mission Control Rename", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
        statusItem.menu = menu
        refresh()
    }

    private func switchItem(title: String, control: NSSwitch, action: Selector) -> NSMenuItem {
        let item = NSMenuItem()
        let label = NSTextField(labelWithString: title)
        label.font = .menuFont(ofSize: 0)
        label.textColor = .labelColor
        control.controlSize = .mini
        control.target = self
        control.action = action
        control.setAccessibilityLabel(title)

        let row = NSStackView(views: [label, NSView(), control])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 3, left: 14, bottom: 3, right: 14)
        row.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            row.topAnchor.constraint(equalTo: container.topAnchor),
            row.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            container.widthAnchor.constraint(greaterThanOrEqualToConstant: 230),
        ])
        container.frame = NSRect(origin: .zero, size: container.fittingSize)
        item.view = container
        return item
    }

    func refresh() {
        enabledSwitch.state = Self.isEnabled ? .on : .off
        loginSwitch.state = LoginItem.isEnabled ? .on : .off
        let trusted = isAccessibilityTrusted()
        let recording = BarCapture.isAvailable
        accessibilityItem.isHidden = trusted
        screenRecordingItem.isHidden = recording
        accessibilitySeparator.isHidden = trusted && recording
    }

    func menuWillOpen(_ menu: NSMenu) {
        refresh()
    }

    @objc private func toggleEnabled(_ sender: NSSwitch) {
        let enabled = sender.state == .on
        Self.isEnabled = enabled
        onEnabledChanged?(enabled)
    }

    @objc private func toggleLogin(_ sender: NSSwitch) {
        LoginItem.setEnabled(sender.state == .on)
        // Reflect what actually happened (registration can fail or need approval).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.loginSwitch.state = LoginItem.isEnabled ? .on : .off
        }
    }

    @objc private func openAccessibility() {
        requestAccessibility()
    }

    @objc private func openScreenRecording() {
        // Asks once; after that macOS only lets the user change it in System Settings.
        if !CGRequestScreenCaptureAccess(),
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// Start-at-login via the modern ServiceManagement API.
enum LoginItem {
    static var isEnabled: Bool {
        switch SMAppService.mainApp.status {
        case .enabled, .requiresApproval: return true
        default: return false
        }
    }

    static func setEnabled(_ enabled: Bool) {
        let service = SMAppService.mainApp
        do {
            if enabled {
                if service.status != .enabled { try service.register() }
                if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            } else if service.status == .enabled || service.status == .requiresApproval {
                try service.unregister()
            }
        } catch {
            NSLog("MissionControlRename: login item change failed: \(error.localizedDescription)")
            if enabled { SMAppService.openSystemSettingsLoginItems() }
        }
    }
}
