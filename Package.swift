// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "AgentsMessager",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "AgentsMessagerCore", targets: ["AgentsMessagerCore"]),
        .executable(name: "AgentsMessager", targets: ["AgentsMessager"])
    ],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.10.0"),
        // The look. An exact version: a new one may change how the app looks.
        .package(url: "https://github.com/roypadina/PadinaDesignSystem", exact: "0.1.9")
    ],
    targets: [
        .target(name: "AgentsMessagerCore"),
        .executableTarget(
            name: "AgentsMessager",
            dependencies: ["AgentsMessagerCore", .product(name: "Sparkle", package: "Sparkle"), "PadinaDesignSystem"],
            // Sparkle.framework is embedded in Contents/Frameworks (Scripts/package_app.sh). The CLI is this same binary, run through
            // the app bundle or the ~/.local/bin symlink, so dyld finds the framework for both.
            // SwiftPM marks a binary as built with the SDK of its oldest macOS (14), and macOS then draws the controls of that time: say which SDK it is.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
                                           "-Xlinker", "-platform_version", "-Xlinker", "macos", "-Xlinker", "14.0", "-Xlinker", "27.0"])]
        ),
        // In-memory relay shared by the Core and app tests.
        .target(name: "AgentsMessagerTestSupport", dependencies: ["AgentsMessagerCore"], path: "Tests/AgentsMessagerTestSupport"),
        .testTarget(name: "AgentsMessagerCoreTests", dependencies: ["AgentsMessagerCore", "AgentsMessagerTestSupport"]),
        .testTarget(name: "AgentsMessagerAppTests", dependencies: ["AgentsMessager", "AgentsMessagerCore", "AgentsMessagerTestSupport", "PadinaDesignSystem"])
    ],
    // Tools 6.0 would switch to the Swift 6 language mode; the code is written for Swift 5 mode.
    swiftLanguageModes: [.v5]
)
