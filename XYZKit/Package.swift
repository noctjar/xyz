// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "XYZKit",
    platforms: [.macOS(.v14)],
    products: [.library(name: "XYZKit", targets: ["XYZKit"])],
    targets: [
        .target(name: "XYZKit"),
        .testTarget(name: "XYZKitTests", dependencies: ["XYZKit"], resources: [.copy("Fixtures")]),
    ]
)
