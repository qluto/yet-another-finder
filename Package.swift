// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "YetAnotherFinder",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "YAF", targets: ["YAF"]),
        .executable(name: "yaf-bench", targets: ["yaf-bench"]),
    ],
    targets: [
        .target(name: "YAFCore"),
        .executableTarget(name: "YAF", dependencies: ["YAFCore"]),
        .executableTarget(name: "yaf-bench", dependencies: ["YAFCore"]),
        .testTarget(name: "YAFCoreTests", dependencies: ["YAFCore"]),
    ]
)
