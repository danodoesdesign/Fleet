// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "DeviceFleet",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .executable(name: "DeviceFleet", targets: ["DeviceFleet"]),
        .executable(name: "DeviceFleetCLI", targets: ["DeviceFleetCLI"]),
        .executable(name: "DeviceFleetMCP", targets: ["DeviceFleetMCP"]),
    ],
    dependencies: [
        .package(url: "https://github.com/danodoesdesign/BarKit.git", .upToNextMinor(from: "0.2.0"))
    ],
    targets: [
        // The device or domain: detection, protocol, state. No SwiftUI.
        .target(name: "DeviceFleetCore"),
        // The model that composes BarKit's services, and the MenuPanel.
        .target(
            name: "DeviceFleetUI",
            dependencies: [
                .product(name: "BarKit", package: "barkit"),
                "DeviceFleetCore",
            ]
        ),
        // The thin app: MenuBarScene plus a MenuBarAppDelegate subclass.
        .executableTarget(
            name: "DeviceFleet",
            dependencies: ["DeviceFleetUI"]
        ),
        .target(
            name: "DeviceFleetAgentSupport",
            dependencies: ["DeviceFleetCore"]
        ),
        .executableTarget(
            name: "DeviceFleetCLI",
            dependencies: ["DeviceFleetAgentSupport"]
        ),
        .executableTarget(
            name: "DeviceFleetMCP",
            dependencies: ["DeviceFleetAgentSupport"]
        ),
        // swift run RenderPreviews <dir>: PNGs of every menu state, light and dark.
        // A developer tool; it is not shipped.
        .executableTarget(
            name: "RenderPreviews",
            dependencies: [
                "DeviceFleetUI",
                .product(name: "BarKitPreviewRender", package: "barkit"),
            ],
            path: "Tools/RenderPreviews"
        ),
        .testTarget(name: "DeviceFleetCoreTests", dependencies: ["DeviceFleetCore"]),
        .testTarget(
            name: "DeviceFleetAgentTests",
            dependencies: ["DeviceFleetAgentSupport"]
        ),
        .testTarget(
            name: "DeviceFleetUITests",
            dependencies: [
                "DeviceFleetUI",
                .product(name: "BarKitTestSupport", package: "barkit"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
