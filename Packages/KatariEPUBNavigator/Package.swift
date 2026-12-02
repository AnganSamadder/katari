// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "KatariEPUBNavigator",
    defaultLocalization: "en",
    platforms: [.iOS(.v15)],
    products: [
        .library(name: "KatariEPUBNavigator", targets: ["KatariEPUBNavigator"]),
    ],
    dependencies: [
        .package(url: "https://github.com/readium/swift-toolkit.git", exact: "3.11.1"),
        .package(url: "https://github.com/ra1028/DifferenceKit.git", exact: "1.3.0"),
        .package(url: "https://github.com/scinfu/SwiftSoup.git", exact: "2.14.5"),
    ],
    targets: [
        .target(name: "KatariNavigatorSupport"),
        .target(
            name: "KatariEPUBNavigator",
            dependencies: [
                "KatariNavigatorSupport",
                .product(name: "ReadiumShared", package: "swift-toolkit"),
                .product(name: "DifferenceKit", package: "DifferenceKit"),
                .product(name: "SwiftSoup", package: "SwiftSoup"),
            ],
            resources: [.copy("EPUB/Assets"), .process("Resources")]
        ),
        .testTarget(
            name: "KatariEPUBNavigatorTests",
            dependencies: ["KatariEPUBNavigator", .product(name: "ReadiumShared", package: "swift-toolkit")]
        ),
    ]
)
