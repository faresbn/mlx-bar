// swift-tools-version: 6.0
// SPDX-License-Identifier: Apache-2.0

import PackageDescription

let package = Package(
    name: "MLXBar",
    platforms: [.macOS("27.0")],
    dependencies: [
        // Pinned exactly (plan §11, R5). Package.resolved is committed, so no
        // Swift dependency changes without a commit.
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", exact: "2.28.1"),
        // Already resolved through Hummingbird; named so the front door can
        // watch a connection close. Pinned to the resolved version.
        .package(url: "https://github.com/apple/swift-nio.git", exact: "2.105.0"),
        // Apple's on-device model (plan §6, M4; §12, O2). MIT. Its engine and
        // OpenAI types; the bridge in Sources/MLXBarCore/Apple adds the rest.
        .package(url: "https://github.com/Arthur-Ficial/apfel.git", exact: "1.17.1"),
    ],
    targets: [
        // Everything shared between threads lives here: the front door, the
        // gate, the ledger, the leases, the registry, the engines and the
        // downloader. Swift 6 mode, so the compiler refuses data races
        // (plan §11, R26).
        .target(
            name: "MLXBarCore",
            dependencies: [
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "ApfelCore", package: "apfel"),
                .product(name: "ApfelEngine", package: "apfel"),
            ],
            path: "Sources/MLXBarCore",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // The app: menus and windows. MainActor-confined by construction and
        // reads snapshots from the core, so it stays in Swift 5 mode.
        .executableTarget(
            name: "MLXBar",
            dependencies: ["MLXBarCore"],
            path: "Sources/MLXBar",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "MLXBarTests",
            // apfel's products too, so the Apple bridge's tests can drive it
            // through a stub GenerationBackend.
            dependencies: [
                "MLXBar", "MLXBarCore",
                .product(name: "ApfelCore", package: "apfel"),
                .product(name: "ApfelEngine", package: "apfel"),
            ],
            path: "Tests/MLXBarTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
