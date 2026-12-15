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
    @State private var page: Page = .record
    @State private var exportTarget: ExportTarget?
    @State private var update: AppUpdate?

    var body: some View {
        VStack(spacing: 0) {
            topBar
            if let update { UpdateBanner(update: update, onSkip: skip(update), onClose: { self.update = nil }) }
            Group {
                switch page {
                case .record: RecordView(onStop: finishRecording)
                case .library: LibraryView(onExport: { exportTarget = ExportTarget(session: $0, autoStart: false) })
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Theme.bg.ignoresSafeArea())
        #if os(macOS)
        .frame(minWidth: 900, minHeight: 600)
        #endif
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
