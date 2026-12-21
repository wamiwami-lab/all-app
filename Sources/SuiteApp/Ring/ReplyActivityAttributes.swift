import ActivityKit
import Foundation

/// Live Activity payload for one voice turn: started when recording
/// begins, shows the turn phase while waiting, and ends holding the
/// reply text so the answer sits on the Lock Screen as a large card
/// (NERV-disaster-app style) instead of a transient banner. Shared
/// verbatim by the app (which publishes) and the widget extension
/// (which renders).
struct ReplyActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var phase: Phase
        /// The reply text; empty until the reply phase.
        var replyText: String
    }

    enum Phase: String, Codable, Hashable {
        case recording
        case thinking
        case reply

        /// Japanese phase label shown on the card.
        var label: String {
            switch self {
            case .recording: return "録音中"
            case .thinking: return "考え中"
            case .reply: return "返信"
            }
        }

        var systemImage: String {
            switch self {
            case .recording: return "mic.fill"
            case .thinking: return "ellipsis.bubble"
            case .reply: return "text.bubble.fill"
            }
        }
    }
}
