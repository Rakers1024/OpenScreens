// swift-tools-version: 6.0

import PackageDescription

// The Remote Desktop Protocol, as a client: what OpenScreens speaks to
// Windows, and to the RDP servers of Linux desktops.
//
// Nothing here is tied to Apple's platforms. It reads and writes the
// protocol, signs in, decodes the picture into a framebuffer and turns input
// into events; the app hands it a byte stream and shows what it draws.
let package = Package(
    name: "RDP",
    platforms: [
        .iOS(.v17),
        .macOS(.v15),
    ],
    products: [
        .library(name: "RDP", targets: ["RDP"]),
        // A TCP byte stream over SwiftNIO, for an app that has no other.
        .library(name: "RDPTools", targets: ["RDPTools"]),
        // `swift run rdp-probe host[:port] user password`: connects, signs in,
        // shows what the server sent and saves the picture.
        .executable(name: "rdp-probe", targets: ["rdp-probe"]),
    ],
    dependencies: [
        // Later swift-system releases require macOS and iOS 26.
        .package(url: "https://github.com/apple/swift-system.git", exact: "1.6.1"),
        // Keep SwiftNIO buildable on the fallback Xcode 26 runner.
        .package(url: "https://github.com/apple/swift-collections.git", exact: "1.7.1"),
        // Hashes and HMAC for NTLM and CredSSP. CryptoKit on Apple's systems.
        .package(url: "https://github.com/apple/swift-crypto.git", "3.0.0" ..< "6.0.0"),
        // TLS, which RDP starts in the middle of a connection, over whatever
        // stream the connection runs on: a socket or an SSH tunnel.
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.95.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.36.0"),
    ],
    targets: [
        .target(
            name: "RDP",
            dependencies: [
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOEmbedded", package: "swift-nio"),
                .product(name: "NIOTLS", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // A TCP byte stream over SwiftNIO, for the probe, the tests and the
        // apps for other systems.
        .target(
            name: "RDPTools",
            dependencies: [
                "RDP",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .executableTarget(
            name: "rdp-probe",
            dependencies: ["RDP", "RDPTools"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "RDPTests",
            dependencies: [
                "RDP",
                "RDPTools",
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
            ],
            // Bitmaps a Windows 11 server sent, for the codecs to decode.
            resources: [.copy("Fixtures")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
