// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Brighton",
    platforms: [.macOS(.v13), .iOS(.v17)],
    products: [.library(name: "BrightonCore", type: .dynamic, targets: ["BrightonEngine"]), .executable(name: "BrightonIOSPrep", targets: ["BrightonIOSPrep"]), .executable(name: "BrightonDiskTool", targets: ["BrightonDiskTool"])],
    targets: [
        .target(
            name: "BrightonJIT",
            path: "core/jit",
            publicHeadersPath: "include"
        ),
        .target(
            name: "BrightonCrypto",
            path: "core/crypto",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedLibrary("crypto", .when(platforms: [.linux, .android])),
                .linkedLibrary("bcrypt", .when(platforms: [.windows]))
            ]
        ),
        // hot paths written in rust, built by scripts/build_rust.sh into build/rust/<host|android>
        .target(
            name: "BrightonRust",
            path: "core/rust",
            exclude: ["Cargo.toml", "Cargo.lock", "src", "target"],
            publicHeadersPath: "include",
            linkerSettings: [
                .unsafeFlags(["-L\(Context.packageDirectory)/build/rust/android"], .when(platforms: [.android])),
                .unsafeFlags(["-L\(Context.packageDirectory)/build/rust/host"], .when(platforms: [.linux, .macOS])),
                .linkedLibrary("brighton_rs"),
            ]
        ),
        .target(name: "BrightonCompression", path: "core/compression", publicHeadersPath: "include", linkerSettings: [.linkedLibrary("z")]),
        .target(name: "BrightonHost", path: "core/host", publicHeadersPath: "include"),
        .target(
            name: "BrightonNet",
            path: "core/net",
            exclude: ["lwip/VENDOR", "lwip/COPYING"],
            publicHeadersPath: "include",
            cSettings: [.headerSearchPath("."), .headerSearchPath("port"), .headerSearchPath("lwip/src/include")],
            linkerSettings: [.linkedLibrary("ws2_32", .when(platforms: [.windows])),
                             .linkedLibrary("bcrypt", .when(platforms: [.windows]))]
        ),
        .executableTarget(name: "BrightonIOSPrep", dependencies: ["BrightonEngine"], path: "tools/ios-prep"),
        .executableTarget(name: "BrightonDiskTool", dependencies: ["BrightonEngine"], path: "tools/disk-tool"),
        .target(
            name: "BrightonEngine",
            dependencies: ["BrightonJIT", "BrightonCrypto", "BrightonCompression", "BrightonNet", "BrightonRust", "BrightonHost"],
            path: "engine"
        ),
        .testTarget(
            name: "BrightonEngineTests",
            dependencies: ["BrightonEngine", "BrightonJIT", "BrightonCrypto", "BrightonRust"],
            path: "tests/swift"
        )
    ],
    swiftLanguageVersions: [.v5]
)
