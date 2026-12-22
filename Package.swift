// swift-tools-version: 6.0
// Pipecat Service Toolbar: a native macOS menu bar app that installs local
// Pipecat speech services (TTS and STT) and serves them on loopback ports.
// Build the .app with `just app-build`; run unbundled with `just app-run`.
import Foundation
import PackageDescription

let testerBuild = ProcessInfo.processInfo.environment["TOOLBAR_TESTER_BUILD"] == "1"

let package = Package(
    name: "PipecatServiceToolbar",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.0")
    ],
    targets: [
        .target(
            name: "PipecatToolbarCore",
            path: "Sources/PipecatToolbarCore",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .executableTarget(
            name: "PipecatServiceToolbar",
            dependencies: ["PipecatToolbarCore"] + (testerBuild ? [] : [.product(name: "Sparkle", package: "Sparkle")]),
            path: "Sources/PipecatServiceToolbar",
            swiftSettings: [.swiftLanguageMode(.v6)] + (testerBuild ? [.define("TOOLBAR_TESTER_BUILD")] : []),
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Accelerate"),
                .linkedFramework("Speech"),
                .linkedFramework("Network"),
            ]
        ),
        .testTarget(
            name: "PipecatServiceToolbarTests",
            dependencies: ["PipecatToolbarCore", "PipecatServiceToolbar"],
            path: "Tests/PipecatServiceToolbarTests",
            // Read by path: real server frames, verified by python_tests/test_macos_catalog_drift.py.
            exclude: ["Fixtures"],
            swiftSettings: testerBuild ? [.define("TOOLBAR_TESTER_BUILD")] : []
        ),
    ]
)
