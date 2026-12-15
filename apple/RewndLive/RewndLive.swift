import ActivityKit
import SwiftUI
import WidgetKit

@main
struct RewndLiveBundle: WidgetBundle {
    var body: some Widget { RecordingLiveActivity() }
}

/// The Lock Screen banner and Dynamic Island for a recording in progress.
///
/// iOS stops the camera once rewnd leaves the screen, so by the time anyone sees this it nearly
/// always says "paused": how many shots are in, how long it has been waiting, and that opening
/// rewnd carries on. Tapping it opens the app.
struct RecordingLiveActivity: Widget {
    private static let accent = Color(red: 0xF5 / 255, green: 0x27 / 255, blue: 0x98 / 255)

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RecordingStatus.self) { context in
            HStack(spacing: 12) {
                icon(context.state).font(.system(size: 26))
                VStack(alignment: .leading, spacing: 2) {
                    Text(headline(context.state)).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                    Text(detail(context)).font(.system(size: 13)).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                }
                Spacer(minLength: 8)
                waited(context.state).font(.system(size: 20, weight: .semibold))
            }
            .padding(.horizontal, 16).padding(.vertical, 14)
            .activityBackgroundTint(Color.black.opacity(0.85))
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { icon(context.state).font(.system(size: 22)).padding(.leading, 4) }
                DynamicIslandExpandedRegion(.trailing) {
                    waited(context.state).font(.system(size: 17, weight: .semibold)).padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(headline(context.state)).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    Text(detail(context)).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
                }
            } compactLeading: {
                icon(context.state)
            } compactTrailing: {
                Text("\(context.state.shots)").font(.system(size: 14, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Self.accent)
            } minimal: {
                icon(context.state)
            }
            .keylineTint(Self.accent)
        }
    }

    private func icon(_ s: RecordingStatus.ContentState) -> some View {
        Image(systemName: s.pausedAt == nil ? "record.circle.fill" : "pause.circle.fill").foregroundStyle(Self.accent)
    }

    private func headline(_ s: RecordingStatus.ContentState) -> String {
        let shots = "\(s.shots) shot\(s.shots == 1 ? "" : "s")"
        return s.pausedAt == nil ? "Recording · \(shots)" : "Paused · \(shots)"
    }

    private func detail(_ context: ActivityViewContext<RecordingStatus>) -> String {
        context.state.pausedAt == nil ? context.attributes.title : "Open rewnd to carry on"
    }

    /// How long it has been paused, counting up by itself. Empty while shots are being taken.
    @ViewBuilder
    private func waited(_ s: RecordingStatus.ContentState) -> some View {
        if let t = s.pausedAt {
            // A dimmed Lock Screen swaps the running clock for words like "<1 minute", so let it shrink.
            Text(t, style: .timer).monospacedDigit().multilineTextAlignment(.trailing)
                .lineLimit(1).minimumScaleFactor(0.5)
                .foregroundStyle(.white).frame(maxWidth: 84, alignment: .trailing)
        }
    }
}
