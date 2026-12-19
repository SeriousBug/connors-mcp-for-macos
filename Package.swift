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
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.65.0")
    ],
    targets: [
        .executableTarget(
            name: "Connors",
            dependencies: [
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio")
            ],
            path: "Sources/Connors",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "ConnorsTests",
            dependencies: ["Connors"],
            path: "Tests/ConnorsTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
