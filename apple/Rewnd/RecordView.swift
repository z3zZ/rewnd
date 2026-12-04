import SwiftUI
#if os(iOS)
import UIKit
#endif

struct RecordView: View {
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var camera: CameraController
    @EnvironmentObject private var recorder: Recorder
    @EnvironmentObject private var store: SessionStore
    @StateObject private var preview = PreviewModel()
    @State private var showSettings = false
    var onStop: () -> Void

    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var hSize
    private var wide: Bool { hSize == .regular }
    #else
    private let wide = true
    #endif

    var body: some View {
        Group {
            if wide {
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        previewArea
                        bottomBar
                    }
                    Rectangle().fill(Theme.line).frame(width: 1)
                    ScrollView { SettingsPanel() }
                        .frame(width: 330)
                        .background(Theme.surface)
                }
            } else {
                VStack(spacing: 0) {
                    previewArea
                    bottomBar
                }
                .sheet(isPresented: $showSettings) {
                    NavigationStack {
                        ScrollView { SettingsPanel() }
                            .background(Theme.surface)
                            .navigationTitle("Settings")
                            #if os(iOS)
                            .navigationBarTitleDisplayMode(.inline)
                            #endif
                            .toolbar {
                                ToolbarItem(placement: .confirmationAction) { Button("Done") { showSettings = false } }
                            }
                    }
                    .presentationDetents([.medium, .large])
                    .preferredColorScheme(.dark)
                }
            }
        }
        .onAppear {
            camera.start(cameraID: settings.prefs.cameraID)
            preview.start(camera: camera, settings: settings, recorder: recorder)
        }
        .onDisappear {
            preview.stop()
            if !recorder.isRecording { camera.stop() }
        }
        .onChange(of: camera.status) {
            if camera.status == .running {
                camera.setLocked(settings.prefs.lockCamera)
                if settings.prefs.exposureBias != 0 { camera.setExposureBias(settings.prefs.exposureBias) }
            }
        }
    }

    // MARK: preview

    private var previewArea: some View {
        ZStack {
            Color.black
            FrameImage(image: preview.image)
                .padding(wide ? 20 : 8)
            statusOverlay
            VStack {
                if let w = recorder.warning {
                    Label(w, systemImage: "exclamationmark.triangle.fill")
                        .font(Theme.sans(13))
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(Capsule().fill(Color.black.opacity(0.75)))
                        .foregroundStyle(Color.yellow)
                        .padding(.top, 12)
                }
                Spacer()
                #if os(iOS)
                if recorder.isRecording {
                    Text("Keep rewnd open while recording. iOS pauses the camera when the app is in the background.")
                        .font(Theme.sans(12))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(Theme.muted)
                        .padding(.horizontal, 20).padding(.bottom, 8)
                }
                #endif
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var statusOverlay: some View {
        switch camera.status {
        case .denied:
            StatusCard(icon: "video.slash", title: "rewnd needs your camera",
                       detail: "Allow camera access to record timelapses. Nothing leaves this device.",
                       action: ("Open Settings", openCameraSettings))
        case .noCamera:
            StatusCard(icon: "video.slash", title: "No camera found",
                       detail: "Plug in a webcam, or use Continuity Camera with your iPhone.", action: nil)
        case .disconnected(let msg):
            StatusCard(icon: "cable.connector.slash", title: "Camera disconnected", detail: msg, action: nil)
        case .failed(let msg):
            StatusCard(icon: "exclamationmark.triangle", title: "Camera problem", detail: msg,
                       action: ("Try again", { camera.start(cameraID: settings.prefs.cameraID) }))
        case .idle, .starting:
            if preview.image == nil { ProgressView().tint(Theme.accent) }
        case .running:
            EmptyView()
        }
    }

    private func openCameraSettings() {
        #if os(iOS)
        if let url = URL(string: UIApplication.openSettingsURLString) { Platform.open(url) }
        #else
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") { Platform.open(url) }
        #endif
    }

    // MARK: bottom bar

    private var bottomBar: some View {
        HStack(alignment: .center, spacing: 16) {
            stats.frame(maxWidth: .infinity, alignment: .leading)
            RecordButton(onStop: onStop)
            HStack(spacing: 10) {
                if !wide {
                    if camera.cameras.count > 1 && !recorder.isRecording {
                        Button { switchCamera() } label: {
                            Image(systemName: "arrow.triangle.2.circlepath.camera").font(.system(size: 18))
                        }
                        .buttonStyle(SecondaryButtonStyle())
                    }
                    Button { showSettings = true } label: {
                        Image(systemName: "slider.horizontal.3").font(.system(size: 18))
                    }
                    .buttonStyle(SecondaryButtonStyle())
                } else {
                    diskSpace
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(Theme.surface)
        .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
    }

    private var stats: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            VStack(alignment: .leading, spacing: 3) {
                if recorder.isRecording {
                    HStack(spacing: 6) {
                        Circle().fill(Theme.accent).frame(width: 8, height: 8)
                        Text(Fmt.elapsed(recorder.elapsed)).font(Theme.mono(16, bold: true)).foregroundStyle(Theme.text)
                    }
                    Text("\(recorder.frameCount) shots · \(String(format: "%.0f", Double(recorder.frameCount) / 30)) s at 30 fps")
                        .font(Theme.mono(11)).foregroundStyle(Theme.muted)
                } else {
                    Text("Every \(Fmt.short(settings.prefs.interval))")
                        .font(Theme.mono(14, bold: true)).foregroundStyle(Theme.text)
                    Text(hourEstimate).font(Theme.mono(11)).foregroundStyle(Theme.muted)
                }
            }
        }
    }

    private var hourEstimate: String {
        let shotsPerHour = 3600 / max(0.5, settings.prefs.interval)
        return "1 h → \(Int(shotsPerHour)) shots"
    }

    private var diskSpace: some View {
        Group {
            if let free = Platform.freeSpace(at: store.root) {
                Text("\(Fmt.bytes(free)) free").font(Theme.mono(11)).foregroundStyle(Theme.muted)
            }
        }
    }

    private func switchCamera() {
        guard let cur = camera.current, let i = camera.cameras.firstIndex(where: { $0.id == cur.id }) else { return }
        let next = camera.cameras[(i + 1) % camera.cameras.count]
        settings.prefs.cameraID = next.id
        camera.select(next.id)
    }
}

struct StatusCard: View {
    let icon: String
    let title: String
    let detail: String
    let action: (String, () -> Void)?

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 30)).foregroundStyle(Theme.accent)
            Text(title).font(Theme.sans(17, semibold: true)).foregroundStyle(Theme.text)
            Text(detail).font(Theme.sans(13)).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
            if let action {
                Button(action.0, action: action.1).buttonStyle(PrimaryButtonStyle()).padding(.top, 4)
            }
        }
        .padding(24)
        .frame(maxWidth: 360)
        .background(RoundedRectangle(cornerRadius: 16).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Theme.line))
    }
}

/// Big magenta button; the ring around it counts down to the next shot.
struct RecordButton: View {
    @EnvironmentObject private var recorder: Recorder
    @EnvironmentObject private var camera: CameraController
    var onStop: () -> Void

    var body: some View {
        Button {
            if recorder.isRecording { onStop() } else { recorder.start() }
        } label: {
            TimelineView(.animation(minimumInterval: 1.0 / 30)) { ctx in
                ZStack {
                    Circle().stroke(Theme.line, lineWidth: 4)
                    Circle()
                        .trim(from: 0, to: recorder.progress(at: ctx.date))
                        .stroke(Theme.accent, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    if recorder.isRecording {
                        RoundedRectangle(cornerRadius: 6).fill(Theme.accent).frame(width: 24, height: 24)
                    } else {
                        Circle().fill(Theme.accent).frame(width: 50, height: 50)
                    }
                }
                .frame(width: 66, height: 66)
                .contentShape(Circle())
            }
        }
        .buttonStyle(.plain)
        .disabled(!recorder.isRecording && camera.status != .running)
        .keyboardShortcut("r", modifiers: .command)
        .help(recorder.isRecording ? "Stop (⌘R)" : "Record (⌘R)")
        .accessibilityLabel(recorder.isRecording ? "Stop recording" : "Start recording")
    }
}
