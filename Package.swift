// swift-tools-version:5.9
import PackageDescription

// SwiftPM manifest used for builds and tests (swift build / swift test).
// The distributable .app bundle is still produced by build.sh from the
// same Sources/ directory. The app target is named "InternalDisplayOffApp"
// because SwiftPM reserves the "InternalDisplayOff" name for the package itself.
let package = Package(
    name: "InternalDisplayOff",
    platforms: [
        .macOS(.v13)
    ],
    targets: [
        .executableTarget(
            name: "InternalDisplayOffApp",
            path: "Sources",
            swiftSettings: [
                .unsafeFlags(["-parse-as-library", "-strict-concurrency=complete"])
            ],
            linkerSettings: [
                .linkedFramework("Cocoa"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Carbon"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("Combine"),
                .linkedFramework("IOKit")
            ]
        ),
        .testTarget(
            name: "InternalDisplayOffTests",
            dependencies: ["InternalDisplayOffApp"],
            path: "Tests/InternalDisplayOffTests"
        )
    ]
)
