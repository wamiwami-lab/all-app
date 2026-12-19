import Foundation

/// Minimal JSON value type so the MA WebSocket API can be spoken without
/// fighting Codable against a schema that evolves between MA releases.
enum JSONValue: Codable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null; return }
        if let b = try? c.decode(Bool.self) { self = .bool(b); return }
        if let n = try? c.decode(Double.self) { self = .number(n); return }
        if let s = try? c.decode(String.self) { self = .string(s); return }
        if let a = try? c.decode([JSONValue].self) { self = .array(a); return }
        if let o = try? c.decode([String: JSONValue].self) { self = .object(o); return }
        self = .null
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n): try c.encode(n)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    var string: String? { if case .string(let s) = self { return s }; return nil }
    var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
    var int: Int? { if case .number(let n) = self { return Int(n) }; return nil }
    var double: Double? { if case .number(let n) = self { return n }; return nil }
    var array: [JSONValue]? { if case .array(let a) = self { return a }; return nil }
    var object: [String: JSONValue]? { if case .object(let o) = self { return o }; return nil }
    subscript(key: String) -> JSONValue? { object?[key] }

    static func from(_ any: Any) -> JSONValue {
        switch any {
        // JSONSerialization hands back NSNumber for both numbers and
        // booleans, and an NSNumber holding `true` can slip past the
        // `as Bool` branch below into the Int branch (becoming .number(1)).
        // Classify NSNumber explicitly via its CF type id first.
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return .bool(n.boolValue) }
            return .number(n.doubleValue)
        case let s as String: return .string(s)
        case let b as Bool: return .bool(b)
        case let i as Int: return .number(Double(i))
        case let d as Double: return .number(d)
        case let a as [Any]: return .array(a.map { from($0) })
        case let o as [String: Any]: return .object(o.mapValues { from($0) })
        default: return .null
        }
    }
}

struct MAPlayer: Identifiable, Sendable {
    let id: String          // player_id
    let name: String
    let available: Bool
    let state: String       // playing / paused / idle
    let volume: Int?

    init?(_ v: JSONValue) {
        guard let id = v["player_id"]?.string else { return nil }
        self.id = id
        self.name = v["name"]?.string ?? id
        self.available = v["available"]?.bool ?? false
        self.state = v["playback_state"]?.string ?? v["state"]?.string ?? "idle"
        self.volume = v["volume_level"]?.int
    }
}

struct MATrack: Identifiable, Sendable {
    let uri: String
    let name: String
    let artists: String
    let album: String
    let duration: Int
    var imageURL: String?

    var id: String { uri }

    init?(_ v: JSONValue) {
        guard let uri = v["uri"]?.string, let name = v["name"]?.string else { return nil }
        self.uri = uri
        self.name = name
        if let arr = v["artists"]?.array {
            self.artists = arr.compactMap { $0["name"]?.string }.joined(separator: ", ")
        } else {
            self.artists = ""
        }
        self.album = v["album"]?["name"]?.string ?? ""
        self.duration = v["duration"]?.int ?? 0
        self.imageURL = MATrack.extractImage(v)
    }

    static func extractImage(_ v: JSONValue) -> String? {
        if let s = v["image"]?.string { return s }
        if let p = v["image"]?["path"]?.string, p.hasPrefix("http") { return p }
        if let imgs = v["metadata"]?["images"]?.array, let first = imgs.first {
            if let p = first["path"]?.string { return p }
            if let s = first.string { return s }
        }
        return nil
    }
}

struct MAPlaylist: Identifiable, Sendable {
    let id: String               // library item_id (db id, used by add/remove calls)
    let name: String
    let uri: String
    var imageURL: String?
    let providerItemID: String?  // e.g. the YouTube Music playlist id
    let providerInstance: String?

    init?(_ v: JSONValue) {
        guard let id = v["item_id"]?.string, let name = v["name"]?.string else { return nil }
        self.id = id
        self.name = name
        self.uri = v["uri"]?.string ?? ""
        self.imageURL = MATrack.extractImage(v)
        let mapping = v["provider_mappings"]?.array?.first
        self.providerItemID = mapping?["item_id"]?.string
        self.providerInstance = mapping?["provider_instance"]?.string
    }
}

struct MAQueueItem: Identifiable, Sendable {
    let queueItemID: String
    let name: String
    let artists: String
    let duration: Int
    let uri: String?
    var imageURL: String?

    var id: String { queueItemID }

    init?(_ v: JSONValue) {
        guard let qid = v["queue_item_id"]?.string else { return nil }
        self.queueItemID = qid
        self.name = v["name"]?.string ?? ""
        if let arr = v["media_item"]?["artists"]?.array {
            self.artists = arr.compactMap { $0["name"]?.string }.joined(separator: ", ")
        } else {
            self.artists = ""
        }
        self.duration = v["duration"]?.int ?? 0
        self.uri = v["media_item"]?["uri"]?.string
        self.imageURL = v["media_item"].flatMap { MATrack.extractImage($0) }
    }
}

struct MAQueueInfo: Sendable {
    var items: Int = 0
    var currentIndex: Int = 0
    var shuffleEnabled: Bool = false
    var repeatMode: String = "off"   // off / one / all
    var state: String = "idle"
    var currentItemName: String = ""
    var currentQueueItemID: String = ""
    var currentItemArtist: String = ""
    var currentImageURL: String?
    var elapsed: Double = 0
    var duration: Double = 0

    init(_ v: JSONValue) {
        items = v["items"]?.int ?? 0
        currentIndex = v["current_index"]?.int ?? 0
        shuffleEnabled = v["shuffle_enabled"]?.bool ?? false
        repeatMode = v["repeat_mode"]?.string ?? "off"
        state = v["state"]?.string ?? "idle"
        elapsed = v["elapsed_time"]?.double ?? 0
        if let cur = v["current_item"] {
            currentItemName = cur["name"]?.string ?? ""
            currentQueueItemID = cur["queue_item_id"]?.string ?? ""
            if let mi = cur["media_item"] {
                if let arr = mi["artists"]?.array {
                    currentItemArtist = arr.compactMap { $0["name"]?.string }.joined(separator: ", ")
                }
                currentImageURL = MATrack.extractImage(mi)
                duration = mi["duration"]?.double ?? cur["duration"]?.double ?? 0
            }
        }
    }
}
