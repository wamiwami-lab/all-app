import Foundation

/// A track the direct (non-MA) playback route can play: everything the
/// player needs is the YouTube video id plus display metadata.
struct DirectTrack: Identifiable, Sendable, Equatable, Codable {
    let videoId: String
    let title: String
    let artist: String
    let album: String
    let duration: Int // seconds, 0 when unknown
    let thumbnailURL: String?

    var id: String { videoId }

    init(videoId: String, title: String, artist: String, album: String,
         duration: Int, thumbnailURL: String?) {
        self.videoId = videoId
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration
        self.thumbnailURL = thumbnailURL
    }

    /// Extract the YouTube video id from an MA media uri
    /// ("ytmusic--<instance>://track/<videoId>"). Returns nil for
    /// non-YouTube items, which the direct route cannot play.
    static func videoId(fromMAURI uri: String) -> String? {
        guard let range = uri.range(of: "://track/") else { return nil }
        let id = String(uri[range.upperBound...])
        return id.isEmpty ? nil : id
    }

    /// Convert an MA track (playlist/search data still comes from MA in
    /// v1; only the audio path bypasses it).
    init?(_ track: MATrack) {
        guard let vid = Self.videoId(fromMAURI: track.uri) else { return nil }
        self.init(videoId: vid, title: track.name, artist: track.artists,
                  album: track.album, duration: track.duration,
                  thumbnailURL: track.imageURL)
    }

    /// Convert a persisted recent track.
    init?(_ recent: RecentTrack) {
        guard let vid = Self.videoId(fromMAURI: recent.uri) else { return nil }
        self.init(videoId: vid, title: recent.name, artist: recent.artists,
                  album: "", duration: 0, thumbnailURL: recent.imageURL)
    }

    /// One object of the relay's /search response.
    init?(relayJSON v: JSONValue) {
        guard let vid = v["videoId"]?.string, let title = v["title"]?.string else { return nil }
        self.init(videoId: vid, title: title,
                  artist: v["artist"]?.string ?? "",
                  album: v["album"]?.string ?? "",
                  duration: v["duration"]?.int ?? 0,
                  thumbnailURL: v["thumbnail"]?.string)
    }
}
