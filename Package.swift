// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Connors",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "Connors", targets: ["Connors"])
    ],
    dependencies: [
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", from: "1.0.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.65.0"),
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.11.0"),
        // Build-time only, for Tools/SecretPatternsGen; the app itself links nothing from it.
        .package(url: "https://github.com/LebJe/TOMLKit.git", from: "0.5.0")
    ],
    targets: [
        .executableTarget(
            name: "Connors",
            dependencies: [
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "Sparkle", package: "Sparkle")
            ],
            path: "Sources/Connors",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"]),
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@loader_path/../Frameworks"])
            ]
        ),
        .testTarget(
            name: "ConnorsTests",
            dependencies: ["Connors"],
            path: "Tests/ConnorsTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "SecretPatternsGen",
            dependencies: [
                .product(name: "TOMLKit", package: "TOMLKit")
            ],
            path: "Tools/SecretPatternsGen",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
