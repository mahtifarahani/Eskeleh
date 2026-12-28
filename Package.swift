// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Eskeleh",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "EskelehModels"),
        .target(name: "EskelehDiscovery", dependencies: ["EskelehModels"]),
        .target(name: "EskelehRuntime", dependencies: ["EskelehModels"]),
        .target(name: "EskelehUI", dependencies: ["EskelehModels"]),
        .executableTarget(name: "Eskeleh", dependencies: ["EskelehModels", "EskelehDiscovery", "EskelehRuntime", "EskelehUI"]),
        .testTarget(name: "EskelehDiscoveryTests", dependencies: ["EskelehDiscovery"]),
        .testTarget(name: "EskelehRuntimeTests", dependencies: ["EskelehRuntime"]),
        .testTarget(name: "EskelehUITests", dependencies: ["EskelehUI"]),
    ],
    swiftLanguageModes: [.v5]
)
