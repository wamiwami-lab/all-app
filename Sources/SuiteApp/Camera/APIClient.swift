import Foundation
import UIKit

struct HistoryItem: Decodable, Identifiable {
    let id: String
    let questionId: Int?
    let createdAt: String?
    let status: String  // "pending" | "answered" | "failed"
    let answer: String?
    let note: String?
}

enum APIError: LocalizedError {
    case badResponse
    case server(String)

    var errorDescription: String? {
        switch self {
        case .badResponse: return "サーバーからの応答が不正でした。"
        case .server(let message): return message
        }
    }
}

/// Talks to the camera relay on the home server. Each call tries the
/// relay base URLs in order (tailnet first, then home LAN).
enum APIClient {
    private struct SubmitResponse: Decodable {
        let ok: Bool
        let id: String?
        let error: String?
    }

    private struct ListResponse: Decodable {
        let ok: Bool
        let items: [HistoryItem]?
        let error: String?
    }

    private struct PairResponse: Decodable {
        let ok: Bool
        let token: String?
        let error: String?
    }

    /// One-tap pairing: while a pairing window is open on the relay
    /// (opened by the operator, valid 10 minutes, single use), fetch the
    /// shared token directly and store it in the Keychain. The token is
    /// never shown on screen.
    static func pair() async throws {
        let payload = Data("{}".utf8)
        var lastError: Error = APIError.badResponse
        for base in CameraConfig.relayBaseURLs {
            do {
                var request = URLRequest(url: base.appendingPathComponent("pairing/claim"))
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = payload
                request.timeoutInterval = 15
                let (responseData, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw APIError.badResponse
                }
                let decoded = try JSONDecoder().decode(PairResponse.self, from: responseData)
                if http.statusCode == 200, decoded.ok, let token = decoded.token, !token.isEmpty {
                    TokenStore.token = token
                    return
                }
                throw APIError.server(decoded.error ?? "ペアリングに失敗しました（\(http.statusCode)）")
            } catch {
                lastError = error
                continue
            }
        }
        throw lastError
    }

    /// Downscale to a long edge of at most 2000px and JPEG-encode (~0.8).
    static func encodeForUpload(_ image: UIImage) -> Data? {
        let maxEdge: CGFloat = 2000
        let size = image.size
        let longEdge = max(size.width, size.height)
        var target = image
        if longEdge > maxEdge {
            let scale = maxEdge / longEdge
            let newSize = CGSize(width: (size.width * scale).rounded(),
                                 height: (size.height * scale).rounded())
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let renderer = UIGraphicsImageRenderer(size: newSize, format: format)
            target = renderer.image { _ in
                image.draw(in: CGRect(origin: .zero, size: newSize))
            }
        }
        return target.jpegData(compressionQuality: 0.8)
    }

    static func submitPhoto(_ image: UIImage, note: String?) async throws -> String {
        guard let data = encodeForUpload(image) else {
            throw APIError.server("写真の変換に失敗しました。")
        }
        let requestId = UUID().uuidString
        var body: [String: Any] = [
            "token": TokenStore.token,
            "image_base64": data.base64EncodedString(),
            "request_id": requestId,
        ]
        if let note, !note.isEmpty { body["note"] = note }
        let payload = try JSONSerialization.data(withJSONObject: body)

        var lastError: Error = APIError.badResponse
        for base in CameraConfig.relayBaseURLs {
            do {
                var request = URLRequest(url: base.appendingPathComponent("submitphotoquestion"))
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = payload
                request.timeoutInterval = 20
                let (responseData, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw APIError.badResponse
                }
                let decoded = try JSONDecoder().decode(SubmitResponse.self, from: responseData)
                if http.statusCode == 200, decoded.ok, let id = decoded.id {
                    return id
                }
                throw APIError.server(decoded.error ?? "送信に失敗しました（\(http.statusCode)）")
            } catch {
                lastError = error
                continue
            }
        }
        throw lastError
    }

    /// Batch send: posts several photos as ONE group. The relay stores
    /// them as a single item, so the group is accepted atomically (all
    /// photos or none) and the board turns it into one question card
    /// holding every photo. `groupId` makes the call idempotent: a
    /// retry with the same id returns the stored group instead of
    /// creating a duplicate.
    static func submitPhotoGroup(_ images: [UIImage], note: String?,
                                 groupId: String) async throws -> String {
        var encoded: [String] = []
        for image in images {
            guard let data = encodeForUpload(image) else {
                throw APIError.server("写真の変換に失敗しました。")
            }
            encoded.append(data.base64EncodedString())
        }
        var body: [String: Any] = [
            "token": TokenStore.token,
            "group_id": groupId,
            "images_base64": encoded,
        ]
        if let note, !note.isEmpty { body["note"] = note }
        let payload = try JSONSerialization.data(withJSONObject: body)

        var lastError: Error = APIError.badResponse
        for base in CameraConfig.relayBaseURLs {
            do {
                var request = URLRequest(url: base.appendingPathComponent("submitphotogroup"))
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = payload
                request.timeoutInterval = 60
                let (responseData, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw APIError.badResponse
                }
                let decoded = try JSONDecoder().decode(SubmitResponse.self, from: responseData)
                if http.statusCode == 200, decoded.ok, let id = decoded.id {
                    return id
                }
                throw APIError.server(decoded.error ?? "送信に失敗しました（\(http.statusCode)）")
            } catch {
                lastError = error
                continue
            }
        }
        throw lastError
    }

    static func fetchHistory() async throws -> [HistoryItem] {
        var components: URLComponents?
        var lastError: Error = APIError.badResponse
        for base in CameraConfig.relayBaseURLs {
            do {
                components = URLComponents(url: base.appendingPathComponent("listphotoquestions"),
                                           resolvingAgainstBaseURL: false)
                components?.queryItems = [URLQueryItem(name: "token", value: TokenStore.token)]
                guard let url = components?.url else { throw APIError.badResponse }
                var request = URLRequest(url: url)
                request.timeoutInterval = 15
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    throw APIError.badResponse
                }
                let decoded = try JSONDecoder().decode(ListResponse.self, from: data)
                guard decoded.ok, let items = decoded.items else {
                    throw APIError.server(decoded.error ?? "履歴の取得に失敗しました。")
                }
                return items
            } catch {
                lastError = error
                continue
            }
        }
        throw lastError
    }
}

/// Local copies of sent photos, so the history tab can show thumbnails
/// without downloading anything.
enum LocalStore {
    struct Record: Codable, Identifiable {
        let id: String
        let note: String?
        let sentAt: Date
    }

    private static var directory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("sent", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static var indexURL: URL { directory.appendingPathComponent("index.json") }

    static func save(id: String, image: UIImage, note: String?) {
        if let data = image.jpegData(compressionQuality: 0.7) {
            try? data.write(to: directory.appendingPathComponent("\(id).jpg"))
        }
        var records = loadRecords()
        records.removeAll { $0.id == id }
        records.append(Record(id: id, note: note, sentAt: Date()))
        if let data = try? JSONEncoder().encode(records) {
            try? data.write(to: indexURL)
        }
    }

    static func loadRecords() -> [Record] {
        guard let data = try? Data(contentsOf: indexURL),
              let records = try? JSONDecoder().decode([Record].self, from: data) else {
            return []
        }
        return records
    }

    static func thumbnail(id: String) -> UIImage? {
        let url = directory.appendingPathComponent("\(id).jpg")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return UIImage(data: data)
    }
}
