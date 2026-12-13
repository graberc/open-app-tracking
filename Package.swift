// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AppTracking",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [.library(name: "AppTracking", targets: ["AppTracking"])],
    targets: [
        .target(name: "AppTracking"),
        .testTarget(name: "AppTrackingTests", dependencies: ["AppTracking"]),
    ]
)
