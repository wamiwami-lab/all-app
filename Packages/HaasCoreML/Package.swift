// swift-tools-version: 5.9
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
// dropped. Sources are byte-identical to upstream; the only change is
// this manifest (tools version lowered to the project's 5.9, platforms
// narrowed to iOS 18, -Onone for CI build speed like IrodoriTTS —
// Core ML inference dominates runtime anyway).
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
    ]
)
