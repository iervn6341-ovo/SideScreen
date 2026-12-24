// swift-tools-version: 5.9
import PackageDescription
import Foundation

let sourcesPath = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .appendingPathComponent("Sources").path

let package = Package(
    name: "SideScreen",
    platforms: [
        // Floor is ScreenCaptureKit basics (12.3) + OSAllocatedUnfairLock /
        // SCStreamConfiguration.capturesAudio (13.0). CGVirtualDisplay is a
        // private API present well before 13 — it does NOT require 14.
        .macOS(.v13)
    ],
    products: [
        .executable(
            name: "SideScreen",
            targets: ["SideScreen"])
    ],
    dependencies: [.package(path: "../Shared/PairingKit")],
    targets: [
        .target(name: "ShadowProcessing", path: "ShadowProcessing"),
        .executableTarget(
            name: "SideScreen",
            dependencies: ["ShadowProcessing", .product(name: "SideScreenPairing", package: "PairingKit")],
            path: "Sources",
            cSettings: [
                .unsafeFlags(["-I", sourcesPath])
            ],
            swiftSettings: [
                .unsafeFlags(["-Xcc", "-fmodule-map-file=\(sourcesPath)/module.modulemap"])
            ]),
        .testTarget(
            name: "SideScreenTests",
            dependencies: ["SideScreen", .product(name: "SideScreenPairing", package: "PairingKit")],
            path: "Tests/SideScreenTests",
            cSettings: [
                .unsafeFlags(["-I", sourcesPath])
            ],
            swiftSettings: [
                .unsafeFlags(["-Xcc", "-fmodule-map-file=\(sourcesPath)/module.modulemap"])
            ]
        )
    ]
)
