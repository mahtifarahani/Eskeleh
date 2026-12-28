// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Bandar",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "BandarModels"),
        .target(name: "BandarDiscovery", dependencies: ["BandarModels"]),
        .target(name: "BandarRuntime", dependencies: ["BandarModels"]),
        .target(name: "BandarUI", dependencies: ["BandarModels"]),
        .executableTarget(name: "Bandar", dependencies: ["BandarModels", "BandarDiscovery", "BandarRuntime", "BandarUI"]),
        .testTarget(name: "BandarDiscoveryTests", dependencies: ["BandarDiscovery"]),
        .testTarget(name: "BandarRuntimeTests", dependencies: ["BandarRuntime"]),
    ],
    swiftLanguageModes: [.v5]
)
