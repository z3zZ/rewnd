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
    @StateObject private var tilt = DeviceTilt()
    /// How far the picture is turned on screen. It follows the phone, except while recording, when the
    /// shot orientation is fixed: the picture then stays put and only the controls keep turning.
    @State private var imageAngle: Double = 0
    /// The zoom when the current pinch began; nil between pinches.
    @State private var pinchStart: Double?
    /// The lock button: the picture and the controls stay as they are when the phone is turned.
    @State private var orientationLocked = false
    @State private var lockedAngle: Double = 0
    /// The angle the controls are turned to: the phone's, or the one it had when the lock went on.
    private var uiAngle: Double { orientationLocked ? lockedAngle : tilt.angle }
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
                        recordingHint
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
                    recordingHint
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
            tilt.start()
            syncImageAngle()
        }
        .onDisappear {
            preview.stop()
            tilt.stop()
            // The lock belongs to this screen: leaving it must not leave the camera locked behind it.
            orientationLocked = false
            camera.setOrientationLock(false)
            if !recorder.isRecording { camera.stop() }
        }
        .onChange(of: camera.status) {
            if camera.status == .running {
                camera.setLocked(settings.prefs.lockCamera)
                if settings.prefs.exposureBias != 0 { camera.setExposureBias(settings.prefs.exposureBias) }
            }
        }
        .onChange(of: tilt.angle) { syncImageAngle() }
        .onChange(of: camera.frameSize) { syncImageAngle() }
        .onChange(of: recorder.isRecording) { syncImageAngle() }
    }

    /// The camera turns its frames to stay level, a moment after the phone is turned. Turn the picture
    /// on screen only once the frame's shape agrees with the way the phone is held, so the two never
    /// disagree for longer than a frame.
    private func syncImageAngle() {
        let size = camera.frameSize
        guard size.width > 0, size.height > 0 else {
            if !recorder.isRecording, !orientationLocked { imageAngle = tilt.angle }
            return
        }
        let frameSideways = size.width > size.height
        // While the orientation is held (recording, or the lock button) the picture stays put, unless
        // it is plainly drawn the wrong way round, as it is after coming back to this screen mid-recording.
        if recorder.isRecording || orientationLocked {
            guard (abs(imageAngle) == 90) != frameSideways else { return }
        }
        if frameSideways == (abs(tilt.angle) == 90) { imageAngle = tilt.angle }
    }

    private func toggleOrientationLock() {
        if orientationLocked {
            orientationLocked = false
            camera.setOrientationLock(false)
            syncImageAngle()
        } else {
            lockedAngle = tilt.angle
            orientationLocked = true
            camera.setOrientationLock(true)
        }
    }

    // MARK: preview

    private var previewArea: some View {
        ZStack {
            Color.black
            Turned(angle: imageAngle) {
                FrameImage(image: preview.image)
                    .padding(wide ? 20 : 8)
            }
            Turned(angle: uiAngle) { previewChrome }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .gesture(pinchToZoom, isEnabled: camera.zoomRange != nil)
        #if os(iOS)
        .onTapGesture(count: 2, perform: flipCamera)
        #endif
    }

    /// Double-tapping the picture flips between the front and back cameras, as it does in the
    /// Camera app. Not while recording: the switch button is hidden then too.
    private func flipCamera() {
        guard !recorder.isRecording, let cur = camera.current,
              let next = CameraController.flipTarget(from: cur.id) else { return }
        settings.prefs.cameraID = next
        camera.select(next)
    }

    /// Pinching the picture zooms the camera, as it does in the Camera app.
    private var pinchToZoom: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                let start = pinchStart ?? camera.zoom
                pinchStart = start
                camera.setZoom(start * value.magnification)
            }
            .onEnded { _ in pinchStart = nil }
    }

    /// Everything drawn over the picture. It turns with the phone, so it always reads upright.
    private var previewChrome: some View {
        ZStack {
            statusOverlay
            if !wide {
                quickControls
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: quickCorner)
                    .animation(.easeInOut(duration: 0.2), value: quickCorner)
            }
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
            }
        }
    }

    /// Shown under the picture, not over it, so it never covers the overlays the video will have.
    @ViewBuilder
    private var recordingHint: some View {
        #if os(iOS)
        if recorder.isRecording {
            Text("Keep rewnd open while recording. iOS pauses the camera when the app is in the background.")
                .font(Theme.sans(12))
                .multilineTextAlignment(.center)
                .foregroundStyle(Theme.muted)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 20).padding(.vertical, 8)
                .background(Color.black)
        }
        #endif
    }

    // MARK: quick controls

    /// The settings worth changing without opening the sheet, as buttons over the picture.
    private var quickControls: some View {
        HStack(spacing: 8) {
            QuickButton(text: Self.intervalLabel(recorder.isRecording ? recorder.interval : settings.prefs.interval), label: "Shot interval") { cycleInterval() }
                .disabled(recorder.isRecording)
                .opacity(recorder.isRecording ? 0.45 : 1)
            QuickButton(icon: "timer", on: settings.prefs.overlay.timer, label: "Stopwatch overlay") {
                settings.prefs.overlay.timer.toggle()
            }
            #if os(iOS)
            if UIDevice.current.userInterfaceIdiom == .phone {
                QuickButton(icon: orientationLocked ? "lock.rotation" : "lock.rotation.open",
                            on: orientationLocked, label: "Lock orientation") { toggleOrientationLock() }
                    .disabled(recorder.isRecording)
                    .opacity(recorder.isRecording ? 0.45 : 1)
            }
            #endif
            if camera.zoomRange != nil, camera.zoom > 1.04 {
                QuickButton(text: String(format: "%.1f×", camera.zoom), on: true, label: "Reset zoom") { camera.setZoom(1) }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    /// The corner the buttons sit in: the first one no overlay is using, so they never cover the
    /// stopwatch, the clock, the caption or the rewnd tag. A corner whose edge also has no centred
    /// overlay is preferred. With every corner taken they go back to the top left.
    private var quickCorner: Alignment {
        let ov = settings.prefs.overlay
        var used: Set<String> = []
        if ov.timer { used.insert(ov.timerPosition) }
        if ov.clock { used.insert(ov.clockPosition) }
        if !ov.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { used.insert(ov.textPosition) }
        if ov.watermark { used.insert(ov.watermarkPosition) }
        let corners: [(String, String, Alignment)] = [
            ("top-left", "top-center", .topLeading), ("top-right", "top-center", .topTrailing),
            ("bottom-left", "bottom-center", .bottomLeading), ("bottom-right", "bottom-center", .bottomTrailing),
        ]
        let free = corners.filter { !used.contains($0.0) }
        return (free.first { !used.contains($0.1) } ?? free.first)?.2 ?? .topLeading
    }

    private static let quickIntervals: [Double] = [1, 2, 5, 10, 30, 60]

    private static func intervalLabel(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        return s >= 60 && s % 60 == 0 ? "\(s / 60)m" : Fmt.short(seconds)
    }

    private func cycleInterval() {
        let cur = settings.prefs.interval
        settings.prefs.interval = Self.quickIntervals.first { $0 > cur } ?? Self.quickIntervals[0]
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
            stats
                .fixedSize()
                .rotationEffect(.degrees(uiAngle))
                .animation(.easeInOut(duration: 0.25), value: uiAngle)
                .frame(maxWidth: .infinity, alignment: .leading)
            RecordButton(onStop: onStop)
            HStack(spacing: 10) {
                if !wide {
                    if camera.cameras.count > 1 && !recorder.isRecording {
                        Button { switchCamera() } label: {
                            Image(systemName: "arrow.triangle.2.circlepath.camera").font(.system(size: 18))
                        }
                        .buttonStyle(SecondaryButtonStyle())
                        .rotationEffect(.degrees(uiAngle))
                    }
                    Button { showSettings = true } label: {
                        Image(systemName: "slider.horizontal.3").font(.system(size: 18))
                    }
                    .buttonStyle(SecondaryButtonStyle())
                    .rotationEffect(.degrees(uiAngle))
                } else {
                    diskSpace
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .animation(.easeInOut(duration: 0.25), value: uiAngle)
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
                    Text(sidewaysBar ? Fmt.shots(recorder.frameCount)
                         : "\(Fmt.shots(recorder.frameCount)) · \(String(format: "%.0f", Double(recorder.frameCount) / 30)) s at 30 fps")
                        .font(Theme.mono(11)).foregroundStyle(Theme.muted)
                } else {
                    Text("Every \(Fmt.short(settings.prefs.interval))")
                        .font(Theme.mono(14, bold: true)).foregroundStyle(Theme.text)
                    Text(sidewaysBar ? "\(Int(3600 / max(0.5, settings.prefs.interval)))/h" : hourEstimate)
                        .font(Theme.mono(11)).foregroundStyle(Theme.muted)
                }
            }
        }
    }

    /// Held on its side, the bar's text is turned in place and has to fit the bar's height.
    private var sidewaysBar: Bool { abs(uiAngle) == 90 }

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

/// A small round-ended button drawn over the camera picture.
struct QuickButton: View {
    var text: String? = nil
    var icon: String? = nil
    var on = false
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if let icon {
                    Image(systemName: icon).font(.system(size: 15, weight: .semibold))
                } else {
                    Text(text ?? "").font(Theme.mono(12, bold: true))
                }
            }
            .frame(minWidth: 30)
            .padding(.horizontal, 10)
            .frame(height: 36)
            .background(Capsule().fill(Color.black.opacity(0.6)))
            .overlay(Capsule().stroke(on ? Theme.accent : Color.white.opacity(0.18)))
            .foregroundStyle(on ? Theme.accent : Theme.text)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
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
