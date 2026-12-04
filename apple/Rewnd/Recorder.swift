import Foundation
import CoreImage
import SwiftUI

/// Takes a shot every `interval` seconds while recording and writes it into the session folder.
@MainActor
final class Recorder: ObservableObject {
    @Published private(set) var isRecording = false
    @Published private(set) var session: Session?
    @Published private(set) var frameCount = 0
    @Published private(set) var startedAt: Date?
    @Published private(set) var lastShotAt: Date?
    @Published private(set) var interval: Double = 10
    @Published var warning: String?

    private let camera: CameraController
    private let settings: AppSettings
    private let store: SessionStore
    private let keepAwake = KeepAwake()
    private let io = DispatchQueue(label: "dev.rewnd.recorder.io", qos: .utility)
    private var timer: Timer?
    private var nextIndex = 1

    init(camera: CameraController, settings: AppSettings, store: SessionStore) {
        self.camera = camera
        self.settings = settings
        self.store = store
    }

    var elapsed: Double {
        guard let s = startedAt else { return 0 }
        return Date().timeIntervalSince(s)
    }

    /// 0…1 through the wait for the next shot, for the ring around the record button.
    func progress(at now: Date) -> Double {
        guard isRecording, let last = lastShotAt ?? startedAt else { return 0 }
        return (now.timeIntervalSince(last) / max(0.5, interval)).clamped(to: 0...1)
    }

    func start() {
        guard !isRecording else { return }
        let prefs = settings.prefs
        let res = camera.frameSize == .zero ? nil : "\(Int(camera.frameSize.width))x\(Int(camera.frameSize.height))"
        do {
            let s = try Session.create(root: store.root, prefs: prefs, camera: camera.current?.name, resolution: res)
            session = s
            nextIndex = s.nextIndex()
        } catch {
            warning = "Couldn't create the session folder: \(error.localizedDescription)"
            return
        }
        interval = max(0.5, prefs.interval)
        frameCount = 0
        startedAt = Date()
        lastShotAt = nil
        warning = nil
        isRecording = true
        camera.lockOrientation(true)
        if prefs.keepAwake { keepAwake.begin() }

        shoot()
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        t.tolerance = min(0.2, interval * 0.05)
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Stops and returns the finished session (nil if nothing was captured).
    @discardableResult
    func stop() -> Session? {
        guard isRecording else { return nil }
        timer?.invalidate()
        timer = nil
        isRecording = false
        keepAwake.end()
        camera.lockOrientation(false)
        let finished = session
        let captured = frameCount
        if let s = finished {
            s.setMeta("ended", Date().timeIntervalSince1970)
            try? s.saveMeta()
        }
        session = nil
        // Let the last JPEG finish writing before the library (or the exporter) reads the folder.
        io.sync {}
        guard let s = finished, captured > 0 else {
            if let s = finished { try? s.delete() }
            store.reload()
            return nil
        }
        store.reload()
        return s
    }

    private func tick() {
        guard isRecording else { return }
        let limit = settings.prefs.autoStopMinutes
        if limit > 0, elapsed >= Double(limit) * 60 {
            NotificationCenter.default.post(name: .rewndAutoStop, object: nil)
            return
        }
        shoot()
    }

    private func shoot() {
        guard let s = session else { return }
        guard let latest = camera.latest, latest.age < max(5, interval * 2) else {
            warning = "No picture from the camera. Skipping shots until it's back."
            return
        }
        warning = nil
        let image = latest.image
        let idx = nextIndex
        nextIndex += 1
        frameCount += 1
        let now = Date().timeIntervalSince1970
        lastShotAt = Date()
        io.async { [weak self] in
            do {
                guard let data = Renderer.shared.jpeg(image) else { throw CocoaError(.fileWriteUnknown) }
                try data.write(to: s.framesDir.appendingPathComponent(Session.frameName(idx)), options: .atomic)
                try s.logFrame(index: idx, time: now)
            } catch {
                DispatchQueue.main.async { self?.warning = "Couldn't save a shot: \(error.localizedDescription)" }
            }
        }
    }
}

extension Notification.Name {
    static let rewndAutoStop = Notification.Name("rewnd.autoStop")
}

/// Pulls the newest camera frame a few times a second and renders it exactly like the export.
@MainActor
final class PreviewModel: ObservableObject {
    @Published private(set) var image: CGImage?

    private var timer: Timer?
    private var busy = false
    private let queue = DispatchQueue(label: "dev.rewnd.preview", qos: .userInitiated)

    func start(camera: CameraController, settings: AppSettings, recorder: Recorder) {
        stop()
        let t = Timer(timeInterval: 1.0 / 15.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh(camera: camera, settings: settings, recorder: recorder) }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func refresh(camera: CameraController, settings: AppSettings, recorder: Recorder) {
        guard !busy, let frame = camera.latest?.image else { return }
        busy = true
        let p = settings.prefs
        let elapsed = recorder.isRecording ? recorder.elapsed : 0
        queue.async { [weak self] in
            let img = Renderer.shared.image(frame, look: p.look, export: p.export, overlay: p.overlay,
                                            elapsed: elapsed, wall: Date(), maxShortSide: 720)
            DispatchQueue.main.async {
                self?.image = img
                self?.busy = false
            }
        }
    }
}
