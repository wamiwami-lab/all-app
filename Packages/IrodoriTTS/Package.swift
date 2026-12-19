// swift-tools-version: 5.9
import PackageDescription

// Vendored subset of Corvelis/irodori-tts-coreml v0.3.1 (Apache-2.0; see
// ../../LICENSE and ../../NOTICE), containing only the IrodoriTTSV5 product
// and its IrodoriModelFiles dependency.
//
// Why vendored: upstream v0.3.1 fails to compile with Xcode 26.3 /
// Swift 6.2.4 at V5Tokenizer.swift:114
//   error: subscript 'subscript(_:)' requires the types 'String.Index'
//          and 'Int' be equivalent
// for `source[first.start..<last.end]` inside a String + Substring + String
// expression. The local copy applies a one-line patch (explicit String(...)
// conversion) so the CI "newest Xcode" selection keeps working without
// pinning an older Xcode. Drop this vendoring once upstream fixes it.
let package = Package(
    name: "IrodoriTTS",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "IrodoriTTSV5", targets: ["IrodoriTTSV5"]),
    ],
    targets: [
        // unsafeFlags -Onone: trial app, CI build speed over optimization
        // (Release clean build took 12+ min). Core ML inference dominates
        // runtime. Local-path package only, so unsafeFlags is acceptable.
        .target(name: "IrodoriModelFiles",
                swiftSettings: [.unsafeFlags(["-Onone"])]),
        .target(name: "IrodoriTTSV5", dependencies: ["IrodoriModelFiles"],
                swiftSettings: [.unsafeFlags(["-Onone"])],
                linkerSettings: [.linkedFramework("Accelerate"), .linkedFramework("AVFoundation"),
                                 .linkedFramework("CoreML")]),
    ]
)
