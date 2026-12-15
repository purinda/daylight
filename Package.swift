// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Daylight",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "Daylight", targets: ["Daylight"])],
    targets: [
        .target(name: "DaylightDiscovery"),
        .target(name: "DaylightHosts"),
        .executableTarget(name: "Daylight", dependencies: ["DaylightDiscovery", "DaylightHosts"]),
        .testTarget(name: "DaylightDiscoveryTests", dependencies: ["DaylightDiscovery"]),
        .testTarget(name: "DaylightHostsTests", dependencies: ["DaylightHosts"]),
        .testTarget(name: "DaylightTests", dependencies: ["Daylight", "DaylightDiscovery", "DaylightHosts"])
    ],
    swiftLanguageVersions: [.v5]
)
