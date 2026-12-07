// swift-tools-version: 5.9
import PackageDescription

// The PBX REST client, its models, the JWT session and the Keychain store,
// shared by the iPhone app and the watch app. No user-facing strings and
// nothing app-only (BoundaryTests).
let package = Package(
    name: "AriaKit",
    platforms: [.iOS("26.0"), .watchOS("26.0"), .macOS("15.0")],
    products: [
        .library(name: "AriaKit", targets: ["AriaKit"]),
    ],
    targets: [
        .target(name: "AriaKit"),
        .testTarget(name: "AriaKitTests", dependencies: ["AriaKit"]),
    ]
)
