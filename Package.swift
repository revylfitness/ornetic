// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "ProfileDeck",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "OrneticPluginSupervisor", targets: ["OrneticPluginSupervisor"]),
        .executable(name: "OrneticLinkRelay", targets: ["OrneticLinkRelay"]),
        .executable(name: "ProfileDeck", targets: ["ProfileDeck"]),
        .library(name: "ProfileKit", targets: ["ProfileKit"]),
        .executable(name: "OrneticGateway", targets: ["OrneticGateway"]),
        .executable(name: "OrneticGatewaySupervisor", targets: ["OrneticGatewaySupervisor"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio-ssl.git", exact: "2.37.8"),
        .package(url: "https://github.com/apple/swift-nio.git", exact: "2.105.3"),
        .package(url: "https://github.com/swift-server/async-http-client.git", exact: "1.37.1"),
        .package(url: "https://github.com/jpsim/Yams.git", exact: "6.3.0"),
        .package(url: "https://github.com/facebook/zstd.git", exact: "1.5.7"),
    ],
    targets: [
        .executableTarget(name: "OrneticPluginSupervisor"),
        .executableTarget(name: "OrneticLinkRelay"),
        .target(name: "CVaporBcrypt"),
        .target(name: "CGatewayCodec", dependencies: [.product(name: "libzstd", package: "zstd")], linkerSettings: [.linkedLibrary("z")]),
        .target(name: "GatewayCore", dependencies: ["CVaporBcrypt", "ProfileKit", .product(name: "Yams", package: "Yams")], linkerSettings: [.linkedFramework("Security"), .linkedLibrary("sqlite3")]),
        .target(name: "GatewayControl", dependencies: ["GatewayCore", "GatewayRuntime"]),
        .target(name: "GatewayRuntime", dependencies: ["GatewayCore", "CGatewayCodec", .product(name: "NIOSSL", package: "swift-nio-ssl"), .product(name: "NIOCore", package: "swift-nio"), .product(name: "NIOPosix", package: "swift-nio"), .product(name: "NIOHTTP1", package: "swift-nio"), .product(name: "NIOWebSocket", package: "swift-nio"), .product(name: "AsyncHTTPClient", package: "async-http-client")]),
        .executableTarget(name: "OrneticGateway", dependencies: ["GatewayRuntime"]),
        .executableTarget(name: "OrneticGatewaySupervisor", dependencies: ["GatewayControl"]),
        .executableTarget(name: "OrneticGatewayRehearsal", dependencies: ["GatewayCore", .product(name:"NIOCore",package:"swift-nio"),.product(name:"NIOPosix",package:"swift-nio"),.product(name:"NIOHTTP1",package:"swift-nio")]),
        .executableTarget(name: "GatewayLab", dependencies: ["GatewayCore", "GatewayControl"]),
        .testTarget(name: "GatewayTests", dependencies: ["GatewayCore", "GatewayControl", "GatewayRuntime"]),
        .target(
            name: "ProfileKit",
            linkerSettings: [.linkedFramework("Security"), .linkedFramework("CoreServices"), .linkedFramework("ServiceManagement")]
        ),
        .target(name: "DeckPresenter", dependencies: ["ProfileKit"]),
        .target(name: "ProfileDeckUI", dependencies: ["ProfileKit", "DeckPresenter", "GatewayControl"]),
        // macOS draws an app with the controls of the SDK its binary is stamped with. The Swift driver hands the
        // linker the deployment target (15.0) for that stamp, although everything is compiled against the current
        // SDK, so the app got the old search field, toolbar and cards. This states the SDK it is really built with.
        // It works because the linker takes the last -platform_version it is given, which isn't documented:
        // scripts/test.sh and scripts/bundle.sh check the stamp (scripts/sdk-check.zsh).
        .executableTarget(name: "ProfileDeck", dependencies: ["ProfileKit", "DeckPresenter", "ProfileDeckUI", "GatewayControl"],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-platform_version", "-Xlinker", "macos", "-Xlinker", "15.0", "-Xlinker", "27.0"])]),
        .testTarget(name: "ProfileKitTests", dependencies: ["ProfileKit", "DeckPresenter", "ProfileDeckUI"]),
    ]
)
