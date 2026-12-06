// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MantosKit",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        .library(name: "MantosKit", targets: ["MantosKit"])
    ],
    targets: [
        .target(name: "MantosKit"),
        .testTarget(name: "MantosKitTests", dependencies: ["MantosKit"])
    ]
)
