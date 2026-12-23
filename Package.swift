// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "MacNotch",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "MacNotch",
            path: "Sources/MacNotch",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("EventKit"),
                .linkedFramework("ServiceManagement"),
            ]
        )
    ]
)
