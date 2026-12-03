// swift-tools-version:6.2
import PackageDescription

// blinkHub: the data feed of the starLOG app (docs/upgrade-plan.md).
let package = Package(
    name: "blinkHub",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "blinkhub", targets: ["blinkhub"]),
    ],
    dependencies: [
        .package(url: "https://github.com/vapor/vapor.git", from: "4.122.0"),
        .package(url: "https://github.com/vapor/fluent.git", from: "4.13.0"),
        .package(url: "https://github.com/vapor/fluent-mysql-driver.git", from: "4.8.0"),
        .package(url: "https://github.com/vapor/mysql-nio.git", from: "1.9.0"),
        .package(url: "https://github.com/vapor/sql-kit.git", from: "3.36.0"),
        .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.37.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", "3.12.0"..<"6.0.0"),
        .package(url: "https://github.com/apple/swift-certificates.git", from: "1.19.0"),
        .package(url: "https://github.com/apple/swift-asn1.git", from: "1.3.0"),
    ],
    targets: [
        // Contract types, geometry, parsers. Foundation only: no Vapor, no NIO.
        .target(name: "BlinkHubCore"),
        // zlib from the system, for the gzip cache files.
        .systemLibrary(name: "CZlib", providers: [.apt(["zlib1g-dev"])]),
        // Brotli from the system, for the pre-compressed snapshot bundles (plan §21).
        .systemLibrary(name: "CBrotli", pkgConfig: "libbrotlienc",
                       providers: [.apt(["libbrotli-dev"]), .brew(["brotli"])]),
        .executableTarget(
            name: "blinkhub",
            dependencies: [
                "BlinkHubCore",
                "CZlib",
                "CBrotli",
                .product(name: "Vapor", package: "vapor"),
                .product(name: "Fluent", package: "fluent"),
                .product(name: "FluentMySQLDriver", package: "fluent-mysql-driver"),
                .product(name: "MySQLNIO", package: "mysql-nio"),
                .product(name: "SQLKit", package: "sql-kit"),
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "SwiftASN1", package: "swift-asn1"),
            ]
        ),
        .testTarget(
            name: "BlinkHubCoreTests",
            dependencies: ["BlinkHubCore"]
        ),
        .testTarget(
            name: "BlinkHubTests",
            dependencies: [
                "blinkhub",
                "BlinkHubCore",
                "CZlib",
                "CBrotli",
                .product(name: "VaporTesting", package: "vapor"),
                .product(name: "Fluent", package: "fluent"),
                .product(name: "SQLKit", package: "sql-kit"),
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "SwiftASN1", package: "swift-asn1"),
                .product(name: "Crypto", package: "swift-crypto"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
