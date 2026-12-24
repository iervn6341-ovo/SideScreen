// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "SideScreenPairing",
    platforms: [.macOS(.v13), .iOS(.v17)],
    products: [.library(name: "SideScreenPairing", targets: ["SideScreenPairing"])],
    dependencies: [.package(url: "https://github.com/adam-fowler/swift-srp.git", exact: "2.4.0")],
    targets: [
        .target(name: "SideScreenPairing", dependencies: [.product(name: "SRP", package: "swift-srp")]),
        .testTarget(name: "SideScreenPairingTests", dependencies: ["SideScreenPairing", .product(name: "SRP", package: "swift-srp")],
                    resources: [.copy("pairing-vector.properties")])
    ])
