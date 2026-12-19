import Foundation

/// Bundled Jarvis reference voice (jarvis-reference.wav, 24 kHz mono, 8.4 s),
/// generated with the current tts-effect (synthetic voice, not a recording
/// of any person).
///
/// The WAV is stored as a base64 text resource (JarvisReferenceB64.txt)
/// because the GitHub connector used to publish this trial cannot push
/// binary files. It must NOT be embedded as a Swift string literal: the
/// previous version concatenated 5,377 string literals in a 608 KB source
/// file, which made Swift type checking explode (CI builds ran 17+ min).
enum JarvisReference {
    /// Writes the reference WAV into Application Support (once) and
    /// returns its URL, so the synthesis engine can reuse the same file
    /// across launches.
    static func persistentURL() -> URL? {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let folder = support.appendingPathComponent("Irodori", isDirectory: true)
        let url = folder.appendingPathComponent("jarvis-reference.wav")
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
            forResource: "JarvisReferenceB64", withExtension: "txt"),
            let encoded = try? String(contentsOf: resource, encoding: .utf8)
        else { return nil }
        return Data(base64Encoded: encoded.filter { !$0.isWhitespace })
    }

    /// Writes the reference WAV to a temporary file and returns its URL.
    static func writeTemporary() -> URL? {
        guard let resource = Bundle.main.url(
            forResource: "JarvisReferenceB64", withExtension: "txt"),
            let encoded = try? String(contentsOf: resource, encoding: .utf8)
        else { return nil }
        let base64 = encoded.filter { !$0.isWhitespace }
        guard let data = Data(base64Encoded: base64) else { return nil }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("jarvis-reference.wav")
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }
}
