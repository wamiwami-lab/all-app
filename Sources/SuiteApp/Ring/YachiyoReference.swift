import Foundation

/// Bundled Yachiyo reference voice (yachiyo-reference.wav, 48 kHz mono,
/// 10.3 s). This is the reference finalized on 2026-12-20
/// (ref-user3-nr3.wav, noise reduction H) for the s2-bright-clear
/// condition; see ~/workspace/irodori-seed-yachiyo/README.md.
///
/// Stored as a base64 text resource (YachiyoReferenceB64.txt) for the
/// same reason as JarvisReference: binary files cannot be pushed
/// through the GitHub connector, and a giant Swift string literal
/// explodes type checking.
enum YachiyoReference {
    /// Writes the reference WAV into Application Support (once) and
    /// returns its URL, so the synthesis engine can reuse the same file
    /// across launches.
    static func persistentURL() -> URL? {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let folder = support.appendingPathComponent("Irodori", isDirectory: true)
        let url = folder.appendingPathComponent("yachiyo-reference.wav")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        guard let data = decodedData() else { return nil }
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    private static func decodedData() -> Data? {
        guard let resource = Bundle.main.url(
            forResource: "YachiyoReferenceB64", withExtension: "txt"),
            let encoded = try? String(contentsOf: resource, encoding: .utf8)
        else { return nil }
        return Data(base64Encoded: encoded.filter { !$0.isWhitespace })
    }
}
