// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "FleetUI",
    platforms: [
        .iOS(.v26),
        .macOS(.v14) // host-side build convenience only; the product targets iOS
    ],
    products: [
        .library(name: "FleetUI", targets: ["FleetUI"])
    ],
    dependencies: [
        .package(path: "../FleetCore"),
        .package(path: "../FleetSecurity"),
        .package(path: "../FleetPersistence"),
        // Issue #5: keep the streaming Markdown implementation private to
        // FleetUI. This is the immutable commit for the v0.7.0 tag. SwiftPM
        // rejects the upstream exact-version requirement because that tag's
        // manifest also depends on HighlightSwift by an unversioned revision;
        // the tag commit is the reproducible v0.7.0 equivalent pin. The
        // Fleet-owned wrapper is the only API surface used by the rest of
        // the app.
        .package(url: "https://github.com/microsoft/SwiftStreamingMarkdown.git", revision: "5f7c04e0558df6146f90d482edb62cb456986bda"),
        // Issue #109 (D6): Fleet draws its own code card and highlights with
        // the SAME HighlightSwift revision SwiftStreamingMarkdown already pins
        // (99c431b), so no new code enters the build and the resolved graph is
        // unchanged. Declared directly only because SwiftPM does not expose a
        // transitive product to FleetUI.
        .package(url: "https://github.com/appstefan/highlightswift", revision: "99c431b38a1444a5fd6a4978307fbbefe3a7af53"),
        // Terminal: SwiftTerm (MIT) draws the VT100/xterm screen. Pinned to
        // the v1.18.0 tag commit because later tags add a build-tool plugin,
        // which CI would have to stop validating. FleetUI only feeds it bytes
        // and forwards keystrokes; the SSH transport lives in FleetNetworking.
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", revision: "7691f85b222a67a66b58499e1b2647443cf0dda7")
    ],
    targets: [
        .target(name: "FleetUI", dependencies: [
            "FleetCore",
            .product(name: "SwiftStreamingMarkdown", package: "SwiftStreamingMarkdown"),
            .product(name: "HighlightSwift", package: "highlightswift"),
            .product(name: "SwiftTerm", package: "SwiftTerm"),
            // FleetSecurity and FleetPersistence are declared now to pin the
            // intended dependency direction; M0 does not yet consume them.
            //
            // FleetNetworking is INTENTIONALLY NOT a dependency: SwiftUI must
            // never depend on JSON-RPC / WebSocket plumbing (M0 hard scope
            // guard). The transport seam (`HermesTransport`) lives in FleetCore
            // and is wired by the composition root only.
            "FleetSecurity",
            "FleetPersistence"
        ], resources: [
            // V7: the FleetWingMark identity asset (white-wing lock/splash
            // mark) + FleetEmptyState artwork, package-local so FleetUI
            // resolves it via Bundle.module.
            .process("Resources")
        ])
    ]
)
