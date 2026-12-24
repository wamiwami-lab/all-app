// swift-tools-version:5.9
import PackageDescription

// ONNX Runtime 1.24.4 for running the Kanaria v1.0 ASR model
// on-device.
//
// Provenance: the binaries are Microsoft's official distribution
// (NuGet Microsoft.ML.OnnxRuntime 1.24.4, runtimes/ios), because the
// upstream Swift package repository
// (microsoft/onnxruntime-swift-package-manager) has been unavailable
// since the 2026-11 Microsoft repository outage. The xcframework is
// trimmed to the ios-arm64 device slice (CI builds device IPAs only)
// and a module map was added (the NuGet framework ships C headers
// without one). The library binary itself is unmodified. MIT
// license: see LICENSE in this directory.
//
// OrtKanaria is a thin C target (fbank front-end + RNN-T greedy
// decoding) so the ONNX Runtime C API is used in its native form;
// Swift only calls the three functions in ort_kanaria.h.
let package = Package(
    name: "OnnxRuntime",
    platforms: [.iOS(.v18)],
    products: [
        .library(name: "OnnxRuntime", targets: ["OrtKanaria"])
    ],
    targets: [
        .binaryTarget(name: "onnxruntime", path: "onnxruntime.xcframework"),
        .target(
            name: "OrtKanaria",
            dependencies: ["onnxruntime"],
            path: "Sources/OrtKanaria",
            publicHeadersPath: "include"
        ),
    ]
)
