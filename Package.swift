// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "DocS",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "DocS", targets: ["DocSApp"]),
        .library(name: "DocSCore", targets: ["DocSCore"]),
    ],
    targets: [
        .target(
            name: "DocSCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "DocSApp",
            dependencies: ["DocSCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "DocSAppTests",
            dependencies: ["DocSApp"],
            exclude: ["Fixtures"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
