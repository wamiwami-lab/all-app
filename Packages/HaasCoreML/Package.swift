// swift-tools-version: 6.0
import PackageDescription

// Vendored copy of the HaasCoreML library from third-intelligence/Haas-ASR
// (Apache-2.0), pinned at commit b4c7a4febb51c91ca8ec9d11e1851ae61022866c —
// the same commit the Haas-ja-v1.5 Core ML conversion job used, so the
// runtime and the converted model directory are guaranteed to match.
//
// Why vendored: upstream ships the package inside the repo at
// ondevice/coreml/swift, which SwiftPM cannot reference as a remote
// dependency (no Package.swift at the repository root). Only the library
// target is kept; the upstream CLI / example-app / test targets are
// dropped. Sources are byte-identical to upstream; the only changes in
// this manifest are the dropped macOS platform and -Onone for CI build
// speed like IrodoriTTS (Core ML inference dominates runtime anyway).
// Tools stays at upstream's 6.0: .iOS(.v18) needs PackageDescription
// 6.0, and swiftLanguageModes keeps the sources in Swift 5 mode.
let package = Package(
    name: "HaasCoreML",
    platforms: [.iOS(.v18)],
    products: [
        .library(name: "HaasCoreML", targets: ["HaasCoreML"]),
    ],
    targets: [
        .target(name: "HaasCoreML",
                resources: [.copy("PrivacyInfo.xcprivacy")],
                swiftSettings: [.unsafeFlags(["-Onone"])],
                linkerSettings: [.linkedFramework("Accelerate"),
                                 .linkedFramework("AVFoundation"),
                                 .linkedFramework("CoreML")]),
    ],
    swiftLanguageModes: [.v5]
)
