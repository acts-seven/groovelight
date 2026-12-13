// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "GroovelightKit",
    platforms: [.macOS(.v15), .iOS(.v26)],
    products: [
        .executable(name: "nu-grid-pilot", targets: ["GridPilot"]),
        .library(name: "BeatKit", targets: ["BeatKit"]),
        .library(name: "PlayerCore", targets: ["PlayerCore"]),
        .library(name: "LibraryKit", targets: ["LibraryKit"]),
        .library(name: "Visualizers", targets: ["Visualizers"]),
        .library(name: "MetadataKit", targets: ["MetadataKit"]),
        .library(name: "Scrobbler", targets: ["Scrobbler"]),
        .library(name: "WirelessSync", targets: ["WirelessSync"]),
        .library(name: "WirelessSyncClient", targets: ["WirelessSyncClient"]),
        .library(name: "ControlKit", targets: ["ControlKit"]),
        .library(name: "Skins", targets: ["Skins"]),
    ],
    dependencies: [
        // A patched copy of SFBAudioEngine 0.14.0: an empty ID3v2 RVA2 channel list no longer
        // calls front() on an empty std::list (which aborts the process). See Vendor/SFBAudioEngine/README.md.
        .package(path: "Vendor/SFBAudioEngine"),
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.9.0"),
    ],
    targets: [
        .target(name: "BeatKit"),
        .executableTarget(name: "GridPilot", dependencies: ["LibraryKit"]),
        .target(
            name: "PlayerCore",
            dependencies: ["BeatKit", .product(name: "SFBAudioEngine", package: "SFBAudioEngine")]
        ),
        .target(
            name: "LibraryKit",
            dependencies: [
                "BeatKit",
                .product(name: "SFBAudioEngine", package: "SFBAudioEngine"),
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),
        .target(
            name: "Visualizers",
            dependencies: ["PlayerCore"]
        ),
        .target(
            name: "MetadataKit",
            dependencies: ["LibraryKit"]
        ),
        .target(
            name: "Scrobbler",
            dependencies: ["LibraryKit", "MetadataKit", .product(name: "GRDB", package: "GRDB.swift")]
        ),
        .target(
            name: "WirelessSync",
            dependencies: ["LibraryKit"]
        ),
        // The device's side of wireless sync (Groovelight for iOS); builds on macOS too, so its tests run against the server.
        .target(
            name: "WirelessSyncClient",
            dependencies: ["WirelessSync", "LibraryKit"]
        ),
        // Now Playing's vintage skins (the turntable, the cassette and its designs, the CD), for the Mac and iOS.
        .target(name: "Skins", resources: [.process("Resources")]),
        // The command line tool talking to the app (no dependencies: the tool links only this).
        .target(name: "ControlKit"),
        .testTarget(
            name: "GroovelightKitTests",
            dependencies: ["BeatKit", "PlayerCore", "LibraryKit", "Visualizers", "MetadataKit", "Scrobbler", "WirelessSync", "WirelessSyncClient", "ControlKit", "Skins", .product(name: "SFBAudioEngine", package: "SFBAudioEngine"), .product(name: "GRDB", package: "GRDB.swift")],
            resources: [.copy("Fixtures")]
        ),
    ]
)
