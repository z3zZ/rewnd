import Foundation
#if os(iOS)
import ActivityKit
import UIKit
#endif

/// The Lock Screen and Dynamic Island note for a recording in progress (iPhone and iPad).
///
/// iOS stops the camera once rewnd leaves the screen, so what it mostly says is "paused, open
/// rewnd to carry on". It is only a display: nothing here reads or writes a session, and if Live
/// Activities are off or a call fails, recording carries on exactly as before. Does nothing on the Mac.
@MainActor
enum LiveStatus {
    #if os(iOS)
    private static var activity: Activity<RecordingStatus>?

    static func began(title: String, interval: Double, shots: Int) {
        endAll()
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let state = RecordingStatus.ContentState(shots: shots, pausedAt: nil)
        activity = try? Activity.request(attributes: RecordingStatus(title: title, interval: interval),
                                         content: .init(state: state, staleDate: nil))
    }

    /// `pausedAt` is when rewnd left the screen, or nil once it is back and shooting.
    static func update(shots: Int, pausedAt: Date?) {
        guard let activity else { return }
        // This runs as the app is being put in the background, so ask for the moment it takes.
        let app = UIApplication.shared
        var task = UIBackgroundTaskIdentifier.invalid
        let finish = { if task != .invalid { app.endBackgroundTask(task); task = .invalid } }
        task = app.beginBackgroundTask(withName: "live status", expirationHandler: finish)
        Task {
            await activity.update(.init(state: .init(shots: shots, pausedAt: pausedAt), staleDate: nil))
            finish()
        }
    }

    static func ended() { endAll() }

    /// At launch: a note left by a run that was killed describes a recording that is no longer going.
    static func clearLeftovers() { endAll() }

    private static func endAll() {
        activity = nil
        let all = Activity<RecordingStatus>.activities
        guard !all.isEmpty else { return }
        Task { for a in all { await a.end(nil, dismissalPolicy: .immediate) } }
    }
    #else
    static func began(title: String, interval: Double, shots: Int) {}
    static func update(shots: Int, pausedAt: Date?) {}
    static func ended() {}
    static func clearLeftovers() {}
    #endif
}
