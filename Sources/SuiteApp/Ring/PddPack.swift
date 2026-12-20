import CryptoKit
import Foundation
import IrodoriTTSV5

/// DeNA PDD distilled DiT packs (2-step / 4-step), converted by weight
/// surgery on the shipped MeanFlow INT8 DiT graph: every named weight in
/// the graph was replaced with the distilled tensor quantized the same
/// way, the step tables were recomputed for the cosine schedule, and the
/// per-step out_proj heads are applied as small patches.
///
/// A pack is three files hosted on the `pdd-assets` branch of the
/// ring-app repository (raw.githubusercontent.com), under `pdd/`:
///   <name>-weight.bin          DiT weights with head 0 baked in (~256 MiB),
///                              split into <name>-weight.bin.partNN chunks
///                              listed in the manifest (repo file-size limits)
///   <name>-step-tables.f2      refined AdaLN modulation per step
///   <name>-out-proj-patches.json  heads 1... as offset+hex patches
/// plus <name>-pack.json with byte counts and SHA-256 for verification.
///
/// On device the pack is expanded into a component-override directory:
/// for each DiT shape in the installed MF bundle and each step, a
/// .mlmodelc whose MIL is copied from the MF bundle and whose weight.bin
/// is a clone of the pack weights with that step's head patched in.
enum PddPack {
    static let releaseBase = URL(string:
        "https://raw.githubusercontent.com/wamiwami-lab/ring-app/pdd-assets/pdd")!

    static func name(for sampler: IrodoriV5Sampler) -> String? {
        switch sampler {
        case .meanFlow: return nil
        case .pdd2: return "pdd2"
        case .pdd4: return "pdd4"
        }
    }

    static func directory(for sampler: IrodoriV5Sampler) -> URL? {
        guard let name = name(for: sampler) else { return nil }
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("Irodori/PDD/\(name)")
    }

    static func overrideDirectory(for sampler: IrodoriV5Sampler) -> URL? {
        directory(for: sampler)?.appendingPathComponent("override")
    }

    static func isInstalled(_ sampler: IrodoriV5Sampler) -> Bool {
        guard let override = overrideDirectory(for: sampler) else { return false }
        let files = FileManager.default
        return files.fileExists(
            atPath: override.appendingPathComponent("step-tables.f2").path)
            && files.fileExists(
                atPath: override.appendingPathComponent("dit.mlmodelc/weights/weight.bin").path)
    }

    struct Manifest: Decodable {
        struct File: Decodable {
            let bytes: UInt64
            let sha256: String
            /// When present, the file is hosted split into these part
            /// files (in order) instead of as a single file.
            let parts: [String]?
        }
        let steps: Int
        let files: [String: File]
    }

    struct Patches: Decodable {
        struct Patch: Decodable {
            let head: Int
            let kind: String
            let dataOffset: Int
            let data: String
            let scaleOffset: Int?
            let scale: String?

            enum CodingKeys: String, CodingKey {
                case head, kind, data, scale
                case dataOffset = "data_offset"
                case scaleOffset = "scale_offset"
            }
        }
        let steps: Int
        let patches: [Patch]
    }

    /// Download and expand a pack. `mfBundle` is the installed MeanFlow
    /// INT8 bundle whose DiT MIL files are reused.
    static func install(
        _ sampler: IrodoriV5Sampler, mfBundle: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        guard let name = name(for: sampler),
              let directory = directory(for: sampler),
              let override = overrideDirectory(for: sampler)
        else { throw IrodoriV5Error.input("PDDパックが指定されていません。") }
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)

        let manifestData = try await download(
            releaseBase.appendingPathComponent("\(name)-pack.json"))
        let manifest = try JSONDecoder().decode(Manifest.self, from: manifestData)
        guard manifest.steps == sampler.steps else {
            throw IrodoriV5Error.model("PDDパックのステップ数が一致しません。")
        }
        let total = manifest.files.values.reduce(UInt64(0)) { $0 + $1.bytes }
        var received: UInt64 = 0
        var local: [String: URL] = [:]
        for fileName in ["weight.bin", "step-tables.f2", "out-proj-patches.json"] {
            guard let entry = manifest.files[fileName] else {
                throw IrodoriV5Error.model("PDDパックのマニフェストが不完全です。")
            }
            let destination = directory.appendingPathComponent(fileName)
            if !(files.fileExists(atPath: destination.path)
                 && (try? sha256(of: destination)) == entry.sha256) {
                let data: Data
                if let parts = entry.parts, !parts.isEmpty {
                    var combined = Data()
                    combined.reserveCapacity(Int(entry.bytes))
                    for part in parts {
                        combined.append(try await download(
                            releaseBase.appendingPathComponent(part)))
                        progress(total == 0 ? 1
                            : Double(received + UInt64(combined.count)) / Double(total))
                    }
                    data = combined
                } else {
                    data = try await download(
                        releaseBase.appendingPathComponent("\(name)-\(fileName)"))
                }
                guard UInt64(data.count) == entry.bytes,
                      sha256(of: data) == entry.sha256
                else { throw IrodoriV5Error.model("PDDパックの検証に失敗しました（\(fileName)）。") }
                try data.write(to: destination, options: .atomic)
            }
            received += entry.bytes
            progress(total == 0 ? 1 : Double(received) / Double(total))
            local[fileName] = destination
        }

        let patches = try JSONDecoder().decode(
            Patches.self, from: Data(contentsOf: local["out-proj-patches.json"]!))
        // Expand into the override directory from scratch.
        try? files.removeItem(at: override)
        try files.createDirectory(at: override, withIntermediateDirectories: true)
        try files.copyItem(
            at: local["step-tables.f2"]!,
            to: override.appendingPathComponent("step-tables.f2"))
        for base in ["dit", "dit-f128k256", "dit-f256k256"] {
            let source = mfBundle.appendingPathComponent("\(base).mlmodelc")
            guard files.fileExists(atPath: source.path) else { continue }
            for step in 0..<sampler.steps {
                let dirName = step == 0 ? base : "\(base)-s\(step)"
                let destination = override.appendingPathComponent("\(dirName).mlmodelc")
                try files.createDirectory(
                    at: destination.appendingPathComponent("weights"),
                    withIntermediateDirectories: true)
                for file in ["model.mil", "coremldata.bin", "metadata.json"] {
                    let from = source.appendingPathComponent(file)
                    if files.fileExists(atPath: from.path) {
                        try files.copyItem(
                            at: from, to: destination.appendingPathComponent(file))
                    }
                }
                let weights = destination.appendingPathComponent("weights/weight.bin")
                // APFS clone where possible; patching then only writes
                // the changed blocks.
                try files.copyItem(at: local["weight.bin"]!, to: weights)
                if step > 0 {
                    let handle = try FileHandle(forWritingTo: weights)
                    defer { try? handle.close() }
                    for patch in patches.patches where patch.head == step {
                        try handle.seek(toOffset: UInt64(patch.dataOffset))
                        try handle.write(contentsOf: Data(hex: patch.data))
                        if let scaleOffset = patch.scaleOffset, let scale = patch.scale {
                            try handle.seek(toOffset: UInt64(scaleOffset))
                            try handle.write(contentsOf: Data(hex: scale))
                        }
                    }
                }
            }
        }
        var folder = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
    }

    static func remove(_ sampler: IrodoriV5Sampler) throws {
        guard let directory = directory(for: sampler) else { return }
        try FileManager.default.removeItem(at: directory)
    }

    private static func download(_ url: URL) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw IrodoriV5Error.model("PDDパックのダウンロードに失敗しました。")
        }
        return data
    }

    private static func sha256(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func sha256(of url: URL) throws -> String {
        sha256(of: try Data(contentsOf: url, options: .mappedIfSafe))
    }
}

extension Data {
    init(hex: String) {
        var data = Data(capacity: hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            data.append(UInt8(hex[index..<next], radix: 16) ?? 0)
            index = next
        }
        self = data
    }
}
