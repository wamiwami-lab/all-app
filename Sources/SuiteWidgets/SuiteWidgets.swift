import ActivityKit
import SwiftUI
import WidgetKit

@main
struct SuiteWidgetsBundle: WidgetBundle {
    var body: some Widget {
        ReplyLiveActivityWidget()
    }
}

/// Live Activity for a voice turn: a large card on the Lock Screen
/// showing the turn phase, then the reply text itself once it lands.
/// The Dynamic Island shows a compact phase indicator, expanding to
/// the same card content.
struct ReplyLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ReplyActivityAttributes.self) { context in
            ReplyCardView(state: context.state)
                .activityBackgroundTint(Color.black.opacity(0.4))
                .activitySystemActionForegroundColor(Color.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.bottom) {
                    ReplyCardView(state: context.state)
                }
            } compactLeading: {
                Image(systemName: context.state.phase.systemImage)
            } compactTrailing: {
                Text(context.state.phase.label)
                    .font(.caption2)
            } minimal: {
                Image(systemName: context.state.phase.systemImage)
            }
            .keylineTint(.orange)
        }
    }
}

/// The card itself, shared by the Lock Screen presentation and the
/// expanded Dynamic Island.
struct ReplyCardView: View {
    let state: ReplyActivityAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: state.phase.systemImage)
                Text("Muse")
                    .font(.headline)
                Spacer()
                Text(state.phase.label)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if state.phase == .reply {
                Text(state.replyText)
                    .font(.body)
                    .lineLimit(8)
            } else if state.phase == .recording {
                Text("話しかけてください")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else if state.phase == .idle {
                Text("待機しています")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                Text("返信を待っています")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
    }
}
