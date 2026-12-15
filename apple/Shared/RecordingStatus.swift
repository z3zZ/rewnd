#if os(iOS)
import ActivityKit
import Foundation

/// What the Live Activity shows for a recording. Shared by the app, which starts and updates it,
/// and the RewndLive extension, which draws it. Display only: nothing here is read back into a session.
struct RecordingStatus: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var shots: Int
        /// When shots stopped because rewnd left the screen. Nil while they're being taken.
        var pausedAt: Date?
    }

    var title: String
    var interval: Double
}
#endif
