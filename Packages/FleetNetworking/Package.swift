// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "FleetNetworking",
    platforms: [
        .iOS(.v26),
        .macOS(.v14) // host-side build convenience only; the product targets iOS
    ],
    products: [
        .library(name: "FleetNetworking", targets: ["FleetNetworking"])
    ],
    dependencies: [
        .package(path: "../FleetCore"),
        // Terminal: Apple's SSH client (Apache-2.0), pinned to the immutable
        // commit of the 0.15.5 tag, and the SwiftNIO release it runs on.
        // Only FleetNetworking links these; FleetUI and the extensions never
        // see NIO (they use the `TerminalConnecting` seam in FleetCore).
        .package(url: "https://github.com/apple/swift-nio-ssh.git", revision: "e5c5ca7f3a57d8a5361e8c773c9ef98d8db3ca7e"),
        .package(url: "https://github.com/apple/swift-nio.git", exact: "2.106.1")
    ],
    targets: [
        .target(name: "FleetNetworking", dependencies: [
            "FleetCore",
            .product(name: "NIOSSH", package: "swift-nio-ssh"),
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio")
        ]),
        .testTarget(
            name: "FleetNetworkingTests",
            dependencies: [
                "FleetNetworking",
                "FleetCore",
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio")
            ]
        )
    ]
)
