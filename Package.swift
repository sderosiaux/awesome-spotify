// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CadenceKit",
    platforms: [.macOS(.v14)],
    products: ["Domain", "Storage", "Spotify", "Fixtures"].map { .library(name: $0, targets: [$0]) },
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", exact: "7.12.1")
    ],
    targets: [
        .target(name: "Domain"),
        .target(name: "Storage", dependencies: ["Domain", .product(name: "GRDB", package: "GRDB.swift")]),
        .target(
            name: "Spotify", dependencies: ["Domain", .product(name: "GRDB", package: "GRDB.swift")],
            resources: [.copy("ArtistStyles.json"), .copy("MusicNames.sqlite")]),
        .target(name: "Fixtures", dependencies: ["Domain", "Spotify"]),
        .testTarget(name: "DomainTests", dependencies: ["Domain"]),
        .testTarget(name: "StorageTests", dependencies: ["Storage", "Domain", .product(name: "GRDB", package: "GRDB.swift")]),
        .testTarget(name: "SpotifyTests", dependencies: ["Spotify", "Domain", .product(name: "GRDB", package: "GRDB.swift")]),
        .testTarget(name: "FixturesTests", dependencies: ["Fixtures", "Storage", "Spotify", "Domain"])
    ],
    swiftLanguageModes: [.v6]
)
