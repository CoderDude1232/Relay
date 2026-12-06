// swift-tools-version:6.0
import Foundation
import PackageDescription

// Relay's App Lock: the PIN lock (Ask / Forget), the distress PIN, the Face ID
// screen lock and the Panic Mode control, as one state machine. The Keychain,
// the database, the relay's PIN guard, Face ID and the shield are seams the
// app fills in, so the tests drive it with fakes.
// Test bundles link libsignal_ffi.a explicitly; see CryptoCore/Package.swift.
let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path

let package = Package(
    name: "AppLock",
    platforms: [
        .iOS(.v17)
    ],
    products: [
        .library(name: "AppLock", targets: ["AppLock"])
    ],
    dependencies: [
        .package(name: "SecureStorage", path: "../SecureStorage"),
        // The tests play the relay's OPRF with libsodium.
        .package(url: "https://github.com/jedisct1/swift-sodium", from: "0.11.0"),
    ],
    targets: [
        .target(
            name: "AppLock",
            dependencies: [
                .product(name: "SecureStorage", package: "SecureStorage"),
            ]
        ),
        .testTarget(
            name: "AppLockTests",
            dependencies: ["AppLock", .product(name: "Clibsodium", package: "swift-sodium")],
            linkerSettings: [
                .unsafeFlags(["-L\(packageDir)/../third_party/libsignal-ffi/ios-simulator"])
            ]
        ),
    ]
)
