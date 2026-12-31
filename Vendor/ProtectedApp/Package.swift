// swift-tools-version: 6.0
import PackageDescription

// All slices come from the same verified, private distribution. There are no
// remote package dependencies and the app imports only the SecureMedia API.
let package = Package(
    name: "ProtectedApp",
    platforms: [.iOS("27.0")],
    products: [
        .library(name: "ProtectedApp", targets: ["SecureMedia", "LiveKitWebRTC", "RustLiveKitFFI"])
    ],
    targets: [
        .binaryTarget(name: "SecureMedia", path: "Distribution/SecureMedia.xcframework"),
        .binaryTarget(name: "LiveKitWebRTC", path: "Distribution/LiveKitWebRTC.xcframework"),
        .binaryTarget(name: "RustLiveKitFFI", path: "Distribution/RustLiveKitFFI.xcframework")
    ]
)
