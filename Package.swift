// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "mission-control-rename",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "MissionControlRename",
            path: "Sources/MissionControlRename",
            swiftSettings: [.unsafeFlags(["-Osize"], .when(configuration: .release))],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("ServiceManagement"),
            ]
        ),
    ]
)
