// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TintPane",
    defaultLocalization: "zh-Hans",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "TintPane", targets: ["TintPane"])
    ],
    targets: [
        .executableTarget(
            name: "TintPane",
            path: "Sources/TintPane",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("Carbon")
            ]
        )
    ],
    swiftLanguageModes: [.v6]
)
