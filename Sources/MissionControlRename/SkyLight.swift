import CoreGraphics
import Foundation

/// A single Space as reported by the window server.
struct SpaceInfo: Equatable {
    let managedID: UInt64
    let uuid: String
    /// 0 = regular desktop, 4 = full-screen app space.
    let type: Int

    var isDesktop: Bool { type == 0 }
}

/// The ordered list of Spaces on one display, in Mission Control order.
struct DisplaySpaces: Equatable {
    /// The window server's display identifier: a display UUID string, or "Main"
    /// when "Displays have separate Spaces" is turned off.
    let displayIdentifier: String
    let spaces: [SpaceInfo]
    let currentSpaceID: UInt64

    /// Stable key under which a custom name is stored for `space`.
    func storageKey(for space: SpaceInfo) -> String {
        // The very first desktop on a display can have an empty UUID; key it by display instead.
        space.uuid.isEmpty ? "primary:\(displayIdentifier)" : space.uuid
    }
}

/// Read-only bindings to the private SkyLight framework. Every symbol is resolved
/// lazily with `dlsym`, so a missing symbol degrades gracefully instead of crashing.
enum SkyLight {
    private typealias MainConnectionFn = @convention(c) () -> Int32
    private typealias CopyManagedDisplaySpacesFn = @convention(c) (Int32) -> Unmanaged<CFArray>?

    private static let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)

    private static func symbol<T>(_ name: String, as _: T.Type) -> T? {
        guard let handle, let pointer = dlsym(handle, name) else { return nil }
        return unsafeBitCast(pointer, to: T.self)
    }

    private static let mainConnection = symbol("SLSMainConnectionID", as: MainConnectionFn.self)
    private static let copyManagedDisplaySpaces = symbol("SLSCopyManagedDisplaySpaces", as: CopyManagedDisplaySpacesFn.self)

    private typealias CreateUUIDFn = @convention(c) (CGDirectDisplayID) -> Unmanaged<CFUUID>?
    private static let createUUID: CreateUUIDFn? = {
        guard let pointer = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGDisplayCreateUUIDFromDisplayID") else { return nil }
        return unsafeBitCast(pointer, to: CreateUUIDFn.self)
    }()

    static var isAvailable: Bool { mainConnection != nil && copyManagedDisplaySpaces != nil }

    /// Snapshot of every display's Spaces, in Mission Control order.
    static func displaySpaces() -> [DisplaySpaces] {
        guard let mainConnection, let copyManagedDisplaySpaces else { return [] }
        let connection = mainConnection()
        guard let array = copyManagedDisplaySpaces(connection)?.takeRetainedValue() as? [[String: Any]] else { return [] }

        return array.compactMap { display in
            guard let identifier = display["Display Identifier"] as? String,
                  let rawSpaces = display["Spaces"] as? [[String: Any]] else { return nil }
            let spaces: [SpaceInfo] = rawSpaces.compactMap { raw in
                guard let id = (raw["ManagedSpaceID"] as? NSNumber)?.uint64Value else { return nil }
                return SpaceInfo(
                    managedID: id,
                    uuid: raw["uuid"] as? String ?? "",
                    type: (raw["type"] as? NSNumber)?.intValue ?? 0
                )
            }
            let current = ((display["Current Space"] as? [String: Any])?["ManagedSpaceID"] as? NSNumber)?.uint64Value ?? 0
            return DisplaySpaces(displayIdentifier: identifier, spaces: spaces, currentSpaceID: current)
        }
    }

    /// The window server identifier string ("UUID") of a CoreGraphics display.
    static func identifier(for displayID: CGDirectDisplayID) -> String? {
        guard let createUUID, let uuid = createUUID(displayID)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String?
    }
}
