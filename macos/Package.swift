// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "LanDrop",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "LanDrop", targets: ["LanDrop"])
    ],
    targets: [
        .executableTarget(
            name: "LanDrop",
            path: "Sources/LanDrop",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Network"),
                .linkedFramework("Security"),
                .linkedFramework("CryptoKit"),
                .linkedFramework("IOKit"),
                .linkedFramework("UserNotifications"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("CoreImage")
            ]
        )
    ]
)
