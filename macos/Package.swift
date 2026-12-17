// swift-tools-version: 5.10
import PackageDescription

let staticLibraries: [String] = [
    "/opt/homebrew/opt/opus/lib/libopus.a",
    "/opt/homebrew/opt/openssl@3/lib/libssl.a",
    "/opt/homebrew/opt/openssl@3/lib/libcrypto.a"
]

let package = Package(
    name: "DormCast",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "DormCastCore",
            targets: ["DormCastCore"]
        ),
        .executable(
            name: "DormCastApp",
            targets: ["DormCastApp"]
        )
    ],
    targets: [
        .target(
            name: "COpus",
            path: "Sources/COpus",
            publicHeadersPath: "include"
        ),
        .target(
            name: "COpenSSL",
            path: "Sources/COpenSSL",
            publicHeadersPath: "include"
        ),
        .target(
            name: "DormCastCore",
            dependencies: ["COpus", "COpenSSL"],
            path: "Sources/DormCastCore",
            resources: [
                .copy("Resources/wwwroot")
            ],
            linkerSettings: [
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("MediaPlayer"),
                .linkedFramework("CoreImage"),
                .linkedFramework("Network"),
                .linkedFramework("Security"),
                .linkedFramework("AppKit"),
                .linkedFramework("UserNotifications"),
                .linkedFramework("IOKit")
            ]
        ),
        .executableTarget(
            name: "DormCastApp",
            dependencies: ["DormCastCore"],
            path: "Sources/DormCastApp",
            linkerSettings: [
                .unsafeFlags(staticLibraries)
            ]
        ),
        .testTarget(
            name: "DormCastCoreTests",
            dependencies: ["DormCastCore"],
            path: "Tests/DormCastCoreTests",
            linkerSettings: [
                .unsafeFlags(staticLibraries)
            ]
        )
    ]
)
