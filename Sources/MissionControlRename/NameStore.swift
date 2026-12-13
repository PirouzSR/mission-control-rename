import Foundation

/// Persists custom desktop names keyed by the Space's window-server UUID.
///
/// A name lives exactly as long as its desktop: when a desktop is removed, its
/// name is forgotten, so a desktop created later starts with the default
/// "Desktop N" title.
final class NameStore {
    static let didChange = Notification.Name("NameStoreDidChange")
    static let maximumLength = 64

    private let defaults: UserDefaults
    private let key = "DesktopNames"
    private var names: [String: String]

    /// The last Space layout we saw, used to tell "desktop removed" apart from
    /// "display unplugged" (which must not forget names).
    private var lastLayout: [String: Set<String>] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.names = defaults.dictionary(forKey: key) as? [String: String] ?? [:]
    }

    func name(forKey storageKey: String) -> String? {
        names[storageKey]
    }

    /// Sets (or clears, when `name` is nil/blank) the custom name for a desktop.
    func setName(_ name: String?, forKey storageKey: String) {
        let trimmed = NameStore.sanitize(name)
        if names[storageKey] == trimmed { return }
        if let trimmed {
            names[storageKey] = trimmed
        } else {
            names.removeValue(forKey: storageKey)
        }
        save()
    }

    static func sanitize(_ name: String?) -> String? {
        guard let name else { return nil }
        let collapsed = name
            .components(separatedBy: .newlines).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return nil }
        return String(collapsed.prefix(maximumLength))
    }

    /// Called whenever the Space layout may have changed. Forgets the names of
    /// desktops that were removed from a display that is still connected.
    func reconcile(with layout: [DisplaySpaces]) {
        var current: [String: Set<String>] = [:]
        for display in layout {
            current[display.displayIdentifier] = Set(display.spaces.filter(\.isDesktop).map { display.storageKey(for: $0) })
        }
        defer { lastLayout = current }
        guard !lastLayout.isEmpty, !current.isEmpty else { return }

        let everywhere = current.values.reduce(into: Set<String>()) { $0.formUnion($1) }
        var removed: [String] = []
        for (display, oldKeys) in lastLayout {
            // Only trust removals on displays that are still present.
            guard current[display] != nil else { continue }
            for key in oldKeys where !everywhere.contains(key) && names[key] != nil {
                removed.append(key)
            }
        }
        guard !removed.isEmpty else { return }
        for key in removed { names.removeValue(forKey: key) }
        save()
    }

    /// At launch, drop names whose desktop no longer exists anywhere the system knows
    /// about (including Spaces of displays that are currently disconnected).
    func purgeUnknown(currentLayout: [DisplaySpaces]) {
        guard !names.isEmpty else { return }
        var known = Set<String>()
        for display in currentLayout {
            for space in display.spaces { known.insert(display.storageKey(for: space)) }
        }
        guard !known.isEmpty else { return } // never purge on an empty/failed snapshot
        known.formUnion(NameStore.uuidsInSpacesPreferences())
        let stale = names.keys.filter { !known.contains($0) && !$0.hasPrefix("primary:") }
        guard !stale.isEmpty else { return }
        for key in stale { names.removeValue(forKey: key) }
        save()
    }

    private func save() {
        defaults.set(names, forKey: key)
        NotificationCenter.default.post(name: NameStore.didChange, object: self)
    }

    /// Every Space UUID mentioned in com.apple.spaces, which also covers displays that
    /// are not connected right now.
    private static func uuidsInSpacesPreferences() -> Set<String> {
        guard let value = CFPreferencesCopyAppValue("SpacesDisplayConfiguration" as CFString, "com.apple.spaces" as CFString) else {
            return []
        }
        var result = Set<String>()
        func walk(_ object: Any) {
            if let dict = object as? [String: Any] {
                for (key, value) in dict {
                    if key == "uuid" || key == "name", let string = value as? String, !string.isEmpty { result.insert(string) }
                    walk(value)
                }
            } else if let array = object as? [Any] {
                array.forEach(walk)
            }
        }
        walk(value)
        return result
    }
}
