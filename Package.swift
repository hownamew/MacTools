// swift-tools-version: 6.0
import PackageDescription

// MacTools — one native, user-space Swift app that unifies:
//   • the event layer (CGEventTap): smooth scrolling and wheel inversion
//   • the device layer (HID++ over IOHIDDevice): battery, device info, DPI, SmartShift, thumb wheel
//
// There is deliberately no privileged helper: HID++ over Bluetooth LE goes through the
// standard HID interface, which needs only the Input Monitoring TCC grant, not root.
let package = Package(
    name: "MacTools",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "MacToolsKit", targets: ["MacToolsKit"]),
        // Development-only diagnostic. Never shipped inside the app bundle.
        .executable(name: "hidprobe", targets: ["hidprobe"]),
        .executable(name: "MacTools", targets: ["MacToolsApp"]),
    ],
    targets: [
        .target(
            name: "MacToolsKit",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "hidprobe",
            dependencies: ["MacToolsKit"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "MacToolsApp",
            dependencies: ["MacToolsKit"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
