// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CppDictate",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "CppDictate",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Carbon"),
                .linkedFramework("CryptoKit"),
                .linkedFramework("Security"),
            ]
        )
    ]
)
