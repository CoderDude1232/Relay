// swift-tools-version:6.0
import Foundation
import PackageDescription

// Test bundles link the prebuilt libsignal_ffi.a explicitly; see CryptoCore/Package.swift.
let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path

// The vendored Argon2 (Sources/CArgon2/vendor/README.md) with every global
// symbol renamed: SQLCipher's libtomcrypt exports blake2b_init too, and a
// clash binds the wrong one. List every non-static symbol the vendored files
// define; `nm` on the built object should show only relay_argon2_ names.
let argon2Settings: [CSetting] = [
        .headerSearchPath("vendor"),
        .define("ARGON2_NO_THREADS"),
        .define("copy_block", to: "relay_argon2_copy_block"),
        .define("xor_block", to: "relay_argon2_xor_block"),
        .define("init_block_value", to: "relay_argon2_init_block_value"),
        .define("allocate_memory", to: "relay_argon2_allocate_memory"),
        .define("free_memory", to: "relay_argon2_free_memory"),
        .define("secure_wipe_memory", to: "relay_argon2_secure_wipe_memory"),
        .define("clear_internal_memory", to: "relay_argon2_clear_internal_memory"),
        .define("FLAG_clear_internal_memory", to: "relay_argon2_FLAG_clear_internal_memory"),
        .define("finalize", to: "relay_argon2_finalize"),
        .define("index_alpha", to: "relay_argon2_index_alpha"),
        .define("fill_memory_blocks", to: "relay_argon2_fill_memory_blocks"),
        .define("validate_inputs", to: "relay_argon2_validate_inputs"),
        .define("fill_first_blocks", to: "relay_argon2_fill_first_blocks"),
        .define("initial_hash", to: "relay_argon2_initial_hash"),
        .define("initialize", to: "relay_argon2_initialize"),
        .define("fill_segment", to: "relay_argon2_fill_segment"),
        .define("blake2b_init_param", to: "relay_argon2_blake2b_init_param"),
        .define("blake2b_init", to: "relay_argon2_blake2b_init"),
        .define("blake2b_init_key", to: "relay_argon2_blake2b_init_key"),
        .define("blake2b_update", to: "relay_argon2_blake2b_update"),
        .define("blake2b_final", to: "relay_argon2_blake2b_final"),
        .define("blake2b", to: "relay_argon2_blake2b"),
        .define("blake2b_long", to: "relay_argon2_blake2b_long"),
]

let package = Package(
    name: "SecureStorage",
    platforms: [
        .iOS(.v17)
    ],
    products: [
        .library(name: "SecureStorage", targets: ["SecureStorage"])
    ],
    dependencies: [
        .package(name: "CryptoCore", path: "../CryptoCore"),
        .package(name: "LibSignalClient", path: "../third_party/libsignal/swift"),
        .package(url: "https://github.com/skiptools/swift-sqlcipher", from: "1.11.0"),
        // The PIN lock's and account password's OPRF (ristretto255); the app
        // already uses it. Argon2id comes from CArgon2 instead (see above).
        .package(url: "https://github.com/jedisct1/swift-sodium", from: "0.11.0"),
    ],
    targets: [
        .target(name: "CArgon2", cSettings: argon2Settings),
        .target(
            name: "SecureStorage",
            dependencies: [
                "CArgon2",
                .product(name: "CryptoCore", package: "CryptoCore"),
                .product(name: "LibSignalClient", package: "LibSignalClient"),
                .product(name: "SQLCipher", package: "swift-sqlcipher"),
                .product(name: "Clibsodium", package: "swift-sodium"),
            ]
        ),
        .testTarget(
            name: "SecureStorageTests",
            dependencies: ["SecureStorage", .product(name: "Clibsodium", package: "swift-sodium")],
            linkerSettings: [
                .unsafeFlags(["-L\(packageDir)/../third_party/libsignal-ffi/ios-simulator"])
            ]
        ),
    ]
)
