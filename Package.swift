// swift-tools-version: 5.10
import Foundation
import PackageDescription

// Scripts/prepare-dependencies.sh builds this static archive once for all scratch paths.
let native = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent(".build/daylight-deps").path
var appModules: [Target.Dependency] = [
    "DaylightDiscovery", "DaylightHosts", "DaylightPairing", "DaylightStream", "DaylightDesktop",
    "DaylightClipboard"
]

var hostingTargets: [Target] = []
#if arch(arm64)
let hostArchive = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent(".build/daylight-host/aarch64-apple-darwin/release").path
appModules.append("DaylightHosting")
hostingTargets = [
    .target(
        name: "CDaylightHost",
        cSettings: [.unsafeFlags(["-I" + native + "/include"])],
        linkerSettings: [.unsafeFlags(["-L" + hostArchive]), .linkedLibrary("daylight_host")]
    ),
    .target(name: "DaylightHosting", dependencies: ["CDaylightHost", "CMoonlight", "DaylightPairing",
                                                   "DaylightHosts", "DaylightClipboard", "DaylightDiscovery"]),
    .testTarget(
        name: "DaylightHostingTests",
        dependencies: ["Daylight", "DaylightHosting", "DaylightHosts", "DaylightPairing",
                       "DaylightDesktop", "DaylightStream", "DaylightClipboard", "DaylightDiscovery",
                       "ContactsGuard"],
        resources: [.copy("Fixtures")],
        swiftSettings: [.define("DAYLIGHT_HOST_TESTS")]
    )
]
#endif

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
        // For the test bundles that load AuthenticationServices.
        .target(name: "ContactsGuard", path: "Tests/ContactsGuard"),
        .testTarget(name: "DaylightDiscoveryTests", dependencies: ["DaylightDiscovery", "ContactsGuard"]),
        .testTarget(name: "DaylightHostsTests", dependencies: ["DaylightHosts"]),
        .testTarget(name: "DaylightClipboardTests", dependencies: ["DaylightClipboard"]),
        .testTarget(name: "DaylightPairingTests", dependencies: ["DaylightPairing", "DaylightHosts", "CMoonlight"]),
        .testTarget(name: "DaylightDesktopTests", dependencies: ["DaylightDesktop", "CMoonlight"]),
        .testTarget(name: "DaylightStreamTests", dependencies: ["DaylightStream", "CMoonlight"]),
        .testTarget(name: "DaylightTests", dependencies: ["Daylight", "ContactsGuard"] + appModules)
    ] + hostingTargets,
    swiftLanguageVersions: [.v5],
    cLanguageStandard: .c11
)
