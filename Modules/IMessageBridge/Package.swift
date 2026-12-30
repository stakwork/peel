// swift-tools-version: 6.0
import PackageDescription

// An optional module: nothing in the main Peel package depends on it, and it
// depends on Peel only for `PeelCore` (the bridge's own Sphinx account).
// The pure logic (`IMessageBridgeKit`) has no Peel dependency and its tests
// run anywhere; the executable needs the Rust core, so it is macOS-only.
// The path dependency's identity is its folder's name: check Peel out in a
// folder called `peel` (see README.md).
var dependencies: [Package.Dependency] = [
    .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.11.1"),
]
var targets: [Target] = [
    .target(
        name: "IMessageBridgeKit",
        dependencies: [.product(name: "GRDB", package: "GRDB.swift")]
    ),
    .testTarget(
        name: "IMessageBridgeKitTests",
        dependencies: ["IMessageBridgeKit", .product(name: "GRDB", package: "GRDB.swift")]
    ),
]
var products: [Product] = [.library(name: "IMessageBridgeKit", targets: ["IMessageBridgeKit"])]

#if os(macOS)
dependencies.append(.package(path: "../.."))
targets.append(
    .executableTarget(
        name: "imessage-bridge",
        dependencies: ["IMessageBridgeKit", .product(name: "PeelCore", package: "peel")]
    )
)
products.append(.executable(name: "imessage-bridge", targets: ["imessage-bridge"]))
#endif

let package = Package(
    name: "IMessageBridge",
    platforms: [.macOS(.v15)],
    products: products,
    dependencies: dependencies,
    targets: targets
)
