// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Octopod",
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "Octopod", targets: ["Octopod"]),
        .executable(name: "mc-hook", targets: ["mc-hook"]),
        .executable(name: "mc-relay", targets: ["mc-relay"]),
        .executable(name: "octopod-agentd", targets: ["octopod-agentd"]),
    ],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", exact: "1.99.4"),
        .package(url: "https://github.com/pointfreeco/swift-snapshot-testing", exact: "1.19.7"),
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1"),
    ],
    targets: [
        .target(name: "MCProtocol"),
        .target(name: "MCSocket", dependencies: ["MCProtocol"]),
        .target(name: "MCCore", dependencies: ["MCProtocol"]),
        .target(name: "MCHost", dependencies: ["MCProtocol", "MCSocket", "MCCore"]),
        .target(name: "MCHookKit", dependencies: ["MCProtocol", "MCSocket"]),
        .target(name: "MCClient", dependencies: ["MCProtocol", "MCSocket"]),
        // G5: the app's own restricted SSH key, host-key pinning and authorized_keys lines.
        .target(name: "MCAccess", dependencies: ["MCProtocol", "MCHost"]),
        // G5: the forced command behind the app's key (`mc-relay`).
        .target(name: "MCRelayKit", dependencies: ["MCProtocol"]),
        .target(name: "MCUpdate", dependencies: [.product(name: "Sparkle", package: "Sparkle")]),
        .target(
            name: "MCUI",
            dependencies: [
                "MCProtocol",
                "MCClient",
                "MCHost",
                "MCUpdate",
                "MCAccess",
                .product(name: "SwiftTerm", package: "SwiftTerm"),
            ]
        ),
        .executableTarget(name: "Octopod", dependencies: ["MCUI", "MCHost"]),
        .executableTarget(name: "mc-hook", dependencies: ["MCHookKit"]),
        .executableTarget(name: "mc-relay", dependencies: ["MCRelayKit"]),
        // The per-session broker that outlives the app. All logic is in MCHost (`Broker/`).
        .executableTarget(name: "octopod-agentd", dependencies: ["MCHost"]),
        .testTarget(name: "MCAccessTests", dependencies: ["MCAccess", "MCHost"]),
        .testTarget(name: "MCRelayKitTests", dependencies: ["MCRelayKit"]),
        .testTarget(name: "MCProtocolTests", dependencies: ["MCProtocol"]),
        .testTarget(name: "MCSocketTests", dependencies: ["MCSocket"]),
        .testTarget(name: "MCCoreTests", dependencies: ["MCCore"]),
        // Fixtures are read from disk by path (#filePath), not bundled.
        .testTarget(name: "MCHostTests", dependencies: ["MCHost"], exclude: ["Fixtures"]),
        .testTarget(name: "MCHookKitTests", dependencies: ["MCHookKit"]),
        .testTarget(name: "MCClientTests", dependencies: ["MCClient"]),
        .testTarget(
            name: "MCUpdateTests",
            dependencies: ["MCUpdate", .product(name: "Sparkle", package: "Sparkle")]
        ),
        .testTarget(
            name: "MCUITests",
            dependencies: [
                "MCUI",
                "MCHost",
                "MCUpdate",
                "MCAccess",
                .product(name: "SnapshotTesting", package: "swift-snapshot-testing"),
            ],
            exclude: ["__Snapshots__", "Feel/__Snapshots__"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
