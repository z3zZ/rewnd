import SwiftUI

@main
struct RewndApp: App {
    #if os(macOS)
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #endif

    @StateObject private var settings: AppSettings
    @StateObject private var store: SessionStore
    @StateObject private var camera: CameraController
    @StateObject private var recorder: Recorder

    init() {
        Fonts.register()
        let settings = AppSettings()
        let store = SessionStore()
        let camera = CameraController()
        _settings = StateObject(wrappedValue: settings)
        _store = StateObject(wrappedValue: store)
        _camera = StateObject(wrappedValue: camera)
        _recorder = StateObject(wrappedValue: Recorder(camera: camera, settings: settings, store: store))
    }

    var body: some Scene {
        WindowGroup {
            // The unit tests run inside the app. They get an empty window, so no camera is opened.
            if Platform.isUnderTest {
                Color.black
            } else {
                ContentView()
                    .environmentObject(settings)
                    .environmentObject(store)
                    .environmentObject(camera)
                    .environmentObject(recorder)
                    .preferredColorScheme(.dark)
                    .tint(Theme.accent)
            }
        }
        #if os(macOS)
        .defaultSize(width: 1240, height: 800)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
        #endif
    }
}

#if os(macOS)
final class AppDelegate: NSObject, NSApplicationDelegate {
    // One window, and it's the recorder: closing it quits instead of leaving a camera open.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
#endif

enum Page: String, CaseIterable, Identifiable {
    case record = "Record", library = "Library"
    var id: String { rawValue }
}

struct ExportTarget: Identifiable {
    let session: Session
    let autoStart: Bool
    var id: URL { session.url }
}

struct ContentView: View {
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var recorder: Recorder
    @EnvironmentObject private var store: SessionStore
    @EnvironmentObject private var camera: CameraController
    @Environment(\.scenePhase) private var scenePhase
    @State private var page: Page = .record
    @State private var exportTarget: ExportTarget?
    @State private var update: AppUpdate?
    @State private var notice: String?
    @State private var pendingContinue: Session?    // waiting for the camera before carrying on
    @State private var unfinished: Session?         // the "last session didn't finish" prompt
    @State private var unfinishedShots = 0
    @State private var checkedUnfinished = false    // asked once per launch
    @State private var leftAt: Date?

    var body: some View {
        VStack(spacing: 0) {
            topBar
            if let update { UpdateBanner(update: update, onSkip: skip(update), onClose: { self.update = nil }) }
            // The record page shows all of this itself; everywhere else a recording must stay in sight.
            if recorder.isRecording, page != .record {
                RecordingBar(onLive: { page = .record }, onStop: finishRecording)
            }
            if let notice { NoticeBanner(text: notice) { self.notice = nil } }
            Group {
                switch page {
                case .record: RecordView(onStop: finishRecording)
                case .library: LibraryView(onExport: { exportTarget = ExportTarget(session: $0, autoStart: false) },
                                           onContinue: requestContinue)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Theme.bg.ignoresSafeArea())
        #if os(macOS)
        .frame(minWidth: 900, minHeight: 600)
        .navigationTitle(recorder.isRecording ? "rewnd · recording" : "rewnd")
        #endif
        .onChange(of: camera.status) { cameraChanged() }
        // Leaving the record page calls off a continue that was still waiting for the camera, so it
        // can't start by itself the next time the page is opened.
        .onChange(of: page) { if page != .record { pendingContinue = nil } }
        .onChange(of: scenePhase) { phaseChanged() }
        .onChange(of: recorder.isRecording) {
            if recorder.isRecording {
                LiveStatus.began(title: recorder.session?.title ?? "rewnd", interval: recorder.interval, shots: recorder.frameCount)
            } else {
                LiveStatus.ended()
            }
        }
        .task { LiveStatus.clearLeftovers() }
        .task(id: notice) {
            guard notice != nil else { return }
            try? await Task.sleep(for: .seconds(9))
            if !Task.isCancelled { notice = nil }
        }
        .alert("Last session didn't finish", isPresented: Binding(get: { unfinished != nil }, set: { _ in })) {
            Button("Continue it") {
                if let s = unfinished { continueNow(s) }
                unfinished = nil
            }
            Button("Leave it", role: .cancel) {
                if let s = unfinished {
                    Task.detached { Recorder.leaveUnfinished(s) }
                }
                unfinished = nil
            }
        } message: {
            Text("\(Fmt.shots(unfinishedShots)) from \(unfinished?.title ?? "it"). Carry on into it?")
        }
        .sheet(item: $exportTarget) { t in
            ExportView(session: t.session, autoStart: t.autoStart)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
        }
        .onReceive(NotificationCenter.default.publisher(for: .rewndAutoStop)) { _ in finishRecording() }
        .task {
            guard settings.prefs.checkUpdates else { return }
            update = await UpdateChecker.check(current: Platform.appVersion, skip: settings.prefs.skipVersion)
        }
    }

    private var topBar: some View {
        HStack(spacing: 14) {
            HStack(spacing: 6) {
                RewindMark(size: 20)
                Wordmark(size: 18)
            }
            Spacer(minLength: 8)
            Picker("", selection: $page) {
                ForEach(Page.allCases) { Text($0.rawValue).tag($0) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(maxWidth: 220)
            Spacer(minLength: 8)
            if recorder.isRecording {
                HStack(spacing: 6) {
                    Circle().fill(Theme.accent).frame(width: 8, height: 8)
                    Text("REC").font(Theme.mono(12, bold: true)).foregroundStyle(Theme.accent)
                }
            } else {
                Color.clear.frame(width: 40, height: 1)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(Theme.surface)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
        .background {
            // ⌘1 / ⌘2 like the desktop app's Ctrl+1 / Ctrl+2
            Button("") { page = .record }.keyboardShortcut("1", modifiers: .command).hidden()
            Button("") { page = .library }.keyboardShortcut("2", modifiers: .command).hidden()
        }
    }

    private func finishRecording() {
        guard let s = recorder.stop() else { return }
        exportTarget = ExportTarget(session: s, autoStart: settings.prefs.autoExport)
    }

    // MARK: carrying on into an earlier session

    /// From the library. The camera is only open on the record page, so go there and start once
    /// the picture is live.
    private func requestContinue(_ s: Session) {
        guard !recorder.isRecording else { notice = Recorder.ContinueError.alreadyRecording.localizedDescription; return }
        page = .record
        if camera.status == .running { continueNow(s) } else { pendingContinue = s }
    }

    private func continueNow(_ s: Session) {
        pendingContinue = nil
        do {
            notice = try recorder.continue(s).joined(separator: " ")
            page = .record
        } catch {
            notice = error.localizedDescription
        }
    }

    private func cameraChanged() {
        switch camera.status {
        case .running:
            if let s = pendingContinue { continueNow(s) } else { checkUnfinished() }
        case .denied, .noCamera, .failed, .disconnected:
            if pendingContinue != nil {
                pendingContinue = nil
                notice = "No camera, so the session wasn't continued."
            }
        case .idle, .starting:
            break
        }
    }

    /// After the app was closed or crashed mid-recording: offer, once per launch and only with a
    /// live camera, to carry on. It never continues without the tap.
    private func checkUnfinished() {
        guard !checkedUnfinished, !recorder.isRecording else { return }
        checkedUnfinished = true
        let root = store.root
        Task {
            let found: (Session, Int)? = await Task.detached {
                Recorder.findUnfinished(in: root).map { ($0, $0.frames().count) }
            }.value
            guard let found, !recorder.isRecording, pendingContinue == nil else { return }
            unfinishedShots = found.1
            unfinished = found.0
        }
    }

    /// iOS pauses the camera while the app is off screen. Say so when it comes back, rather than
    /// leaving a silent hole in the recording.
    private func phaseChanged() {
        guard !Platform.isMac else { return }
        switch scenePhase {
        case .background:
            if recorder.isRecording, leftAt == nil {
                leftAt = Date()
                LiveStatus.update(shots: recorder.frameCount, pausedAt: leftAt)
            }
        case .active:
            if let t = leftAt, recorder.isRecording {
                let gap = Date().timeIntervalSince(t)
                if gap > max(5, recorder.interval * 1.5) {
                    notice = "Paused for \(Fmt.short(gap)) while rewnd was closed. No shots were taken then."
                }
            }
            if leftAt != nil, recorder.isRecording { LiveStatus.update(shots: recorder.frameCount, pausedAt: nil) }
            leftAt = nil
        default:
            break
        }
    }

    private func skip(_ u: AppUpdate) -> () -> Void {
        { settings.prefs.skipVersion = u.version; update = nil }
    }
}

/// "rewnd 1.1 is out" — opens the App Store listing.
struct UpdateBanner: View {
    let update: AppUpdate
    var onSkip: () -> Void
    var onClose: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.down.circle.fill").foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 1) {
                Text("rewnd \(update.version) is out").font(Theme.sans(13, semibold: true)).foregroundStyle(Theme.text)
                if !update.notes.isEmpty {
                    Text(update.notes).font(Theme.sans(12)).foregroundStyle(Theme.muted).lineLimit(1)
                }
            }
            Spacer()
            Button("Skip this version", action: onSkip).buttonStyle(.plain).font(Theme.sans(12)).foregroundStyle(Theme.muted)
            Button("Update") { Platform.open(update.url) }.buttonStyle(PrimaryButtonStyle())
            Button(action: onClose) { Image(systemName: "xmark") }.buttonStyle(.plain).foregroundStyle(Theme.muted)
        }
        .padding(.horizontal, 18).padding(.vertical, 10)
        .background(Theme.raised)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
    }
}

/// The recording, kept in sight on every page but the record page: state, elapsed time, shots, a
/// countdown to the next one, and the two things worth doing about it.
struct RecordingBar: View {
    @EnvironmentObject private var recorder: Recorder
    @EnvironmentObject private var camera: CameraController
    var onLive: () -> Void
    var onStop: () -> Void

    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var hSize
    private var compact: Bool { hSize == .compact }
    #else
    private let compact = false
    #endif

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { ctx in
            // No picture means no shots: say that instead of counting down to one that won't come.
            let dropped = camera.status != .running || recorder.warning != nil
            HStack(spacing: compact ? 8 : 12) {
                Circle().fill(dropped ? Color.yellow : Theme.accent).frame(width: 8, height: 8)
                if !compact {
                    Text(dropped ? "Camera dropped" : "Recording")
                        .font(Theme.sans(13, semibold: true)).foregroundStyle(dropped ? Color.yellow : Theme.text)
                }
                Text(Fmt.elapsed(recorder.elapsed)).font(Theme.mono(13, bold: true)).foregroundStyle(Theme.text)
                Text(detail(dropped: dropped, now: ctx.date))
                    .font(Theme.mono(11)).foregroundStyle(dropped && compact ? Color.yellow : Theme.muted).lineLimit(1)
                Spacer(minLength: 4)
                if compact {
                    Button(action: onLive) { Image(systemName: "video.fill") }
                        .buttonStyle(SecondaryButtonStyle()).accessibilityLabel("Back to live view")
                    Button(action: onStop) { Image(systemName: "stop.fill") }
                        .buttonStyle(PrimaryButtonStyle()).accessibilityLabel("Stop recording")
                } else {
                    Button("Back to live view", action: onLive).buttonStyle(SecondaryButtonStyle())
                    Button("Stop", action: onStop).buttonStyle(PrimaryButtonStyle())
                }
            }
        }
        .padding(.horizontal, compact ? 12 : 18).padding(.vertical, 8)
        .background(compact ? AnyShapeStyle(Theme.raised) : AnyShapeStyle(Theme.surface))
        .clipShape(RoundedRectangle(cornerRadius: compact ? 22 : 0))
        .padding(.horizontal, compact ? 10 : 0).padding(.top, compact ? 8 : 0)
        .overlay(alignment: .bottom) { if !compact { Rectangle().fill(Theme.line).frame(height: 1) } }
    }

    private func detail(dropped: Bool, now: Date) -> String {
        let shots = Fmt.shots(recorder.frameCount)
        if dropped { return compact ? "camera dropped" : "\(shots) · no shots until it's back" }
        guard let last = recorder.lastShotAt ?? recorder.startedAt else { return shots }
        let left = max(0, recorder.interval - now.timeIntervalSince(last))
        return "\(shots) · next in \(Int(left.rounded(.up)))s"
    }
}

/// A line that needs saying once: what carrying on changed, or why something didn't happen.
struct NoticeBanner: View {
    let text: String
    var onClose: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "info.circle.fill").foregroundStyle(Theme.accent)
            Text(text).font(Theme.sans(13)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(action: onClose) { Image(systemName: "xmark") }.buttonStyle(.plain).foregroundStyle(Theme.muted)
                .accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, 18).padding(.vertical, 10)
        .background(Theme.raised)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
    }
}
