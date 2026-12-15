// swift-tools-version: 5.10
import Foundation
import PackageDescription

// Scripts/prepare-dependencies.sh builds this static archive once for all scratch paths.
let native = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent(".build/daylight-deps").path
let appModules: [Target.Dependency] = [
    "DaylightDiscovery", "DaylightHosts", "DaylightPairing", "DaylightStream", "DaylightDesktop",
    "DaylightClipboard"
]

let package = Package(
    name: "Daylight",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "Daylight", targets: ["Daylight"])],
    targets: [
        .target(
            name: "CMoonlight",
            linkerSettings: [
                .unsafeFlags(["-L" + native]), .linkedLibrary("DaylightCore"),
                .linkedFramework("AudioToolbox")
            ]
        ),
        .target(name: "DaylightDiscovery"),
        .target(name: "DaylightHosts"),
        .target(name: "DaylightClipboard"),
        .target(name: "DaylightPairing", dependencies: ["DaylightHosts", "CMoonlight"]),
        .target(name: "DaylightDesktop", dependencies: ["CMoonlight"]),
        .target(name: "DaylightStream", dependencies: ["CMoonlight"]),
        .executableTarget(name: "Daylight", dependencies: appModules),
        .testTarget(name: "DaylightDiscoveryTests", dependencies: ["DaylightDiscovery"]),
        .testTarget(name: "DaylightHostsTests", dependencies: ["DaylightHosts"]),
        .testTarget(name: "DaylightClipboardTests", dependencies: ["DaylightClipboard"]),
        .testTarget(name: "DaylightPairingTests", dependencies: ["DaylightPairing", "DaylightHosts", "CMoonlight"]),
        .testTarget(name: "DaylightDesktopTests", dependencies: ["DaylightDesktop", "CMoonlight"]),
        .testTarget(name: "DaylightStreamTests", dependencies: ["DaylightStream", "CMoonlight"]),
        .testTarget(name: "DaylightTests", dependencies: ["Daylight"] + appModules)
    ],
    swiftLanguageVersions: [.v5],
    cLanguageStandard: .c11
)
