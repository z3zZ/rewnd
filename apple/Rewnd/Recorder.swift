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
    private var resumed = false   // this run carries on an earlier session rather than starting one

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
        resumed = false
        frameCount = 0
        begin(interval: prefs.interval)
    }

    enum ContinueError: LocalizedError {
        case alreadyRecording, noCamera, gone, cantWrite(String)
        var errorDescription: String? {
            switch self {
            case .alreadyRecording: return "Stop this recording first, then carry on the other one."
            case .noCamera: return "No camera yet. Wait for the picture to show up, then try again."
            case .gone: return "That session's folder isn't there any more."
            case .cantWrite(let m): return "Couldn't write to the session folder: \(m)"
            }
        }
    }

    /// Carry on recording into an earlier session: same folder, frames numbered on from its last
    /// one, at its own interval so both parts play at the same speed. The saved interval preference
    /// isn't changed. Returns short notes worth showing (a cleared trim end, a different shape).
    @discardableResult
    func `continue`(_ earlier: Session) throws -> [String] {
        guard !isRecording else { throw ContinueError.alreadyRecording }
        guard camera.status == .running else { throw ContinueError.noCamera }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: earlier.url.path, isDirectory: &isDir), isDir.boolValue else {
            throw ContinueError.gone
        }
        let s = Session.open(earlier.url)   // fresh: the library's copy can be older than session.json
        let existing = s.frames()
        let first: Int, cleared: Bool
        do { (first, cleared) = try s.beginPart() }
        catch { throw ContinueError.cantWrite(error.localizedDescription) }

        let own = (s.meta("interval") as? NSNumber)?.doubleValue ?? 0
        let every = own > 0 ? own : settings.prefs.interval
        var notes = ["Back into \(s.title). New shots start at \(first), one every \(Fmt.short(max(0.5, every)))."]
        if cleared { notes.append("Its trim end is cleared so the new shots make it into the video. Cuts are kept.") }
        if let last = existing.last, let was = imageSize(last), camera.frameSize != .zero, was != camera.frameSize {
            let now = camera.frameSize
            // Same picture turned on its side: the phone is held differently from the earlier part.
            notes.append(was.width == now.height && was.height == now.width
                ? "The camera is turned differently from the earlier part, so the two parts will be different shapes."
                : "The camera size has changed since, so the video will scale the two parts to match.")
        }

        session = s
        nextIndex = first
        resumed = true
        frameCount = existing.count
        begin(interval: every)
        return notes
    }

    private func begin(interval every: Double) {
        let prefs = settings.prefs
        interval = max(0.5, every)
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
        let wasResumed = resumed
        resumed = false
        // Only "ended" changes, on top of session.json as it is on disk: a rename or a trim saved
        // by another screen while this was recording stays, and so does a continued session's look.
        try? finished?.updateMeta(["ended": Date().timeIntervalSince1970])
        session = nil
        // Let the last JPEG finish writing before the library (or the exporter) reads the folder.
        io.sync {}
        let kept = finished.flatMap { Self.keepOrDiscard($0, createdByThisRun: !wasResumed) }
        store.reload()
        return kept
    }

    /// The session if it has anything in it. A session with no frames at all is removed, but only
    /// when this run created its folder: one carried on into is never deleted here, whatever a
    /// listing of it says, because it can hold hours of earlier shots.
    nonisolated static func keepOrDiscard(_ s: Session, createdByThisRun: Bool) -> Session? {
        if !s.frames().isEmpty { return s }
        if createdByThisRun { try? s.delete() }
        return nil
    }

    nonisolated static let unfinishedHours = 12.0

    /// After the app was closed or crashed mid-recording: the most recent session that never got
    /// its "ended", has frames, and whose last shot is under 12 hours old. Reads only.
    nonisolated static func findUnfinished(in root: URL, now: Double = Date().timeIntervalSince1970) -> Session? {
        let cutoff = now - unfinishedHours * 3600
        var best: (Session, Double)?
        for s in SessionStore.scan(root) where s.hasMeta && !s.hasEnded {
            guard let t = s.lastShot(), t >= cutoff, !s.frames().isEmpty else { continue }
            if best == nil || t > best!.1 { best = (s, t) }
        }
        return best?.0
    }

    /// "Leave it": mark the session finished, at its last shot, so it isn't offered again.
    nonisolated static func leaveUnfinished(_ session: Session) {
        let s = Session.open(session.url)
        guard !s.hasEnded, FileManager.default.fileExists(atPath: s.url.path) else { return }
        try? s.updateMeta(["ended": s.lastShot() ?? Date().timeIntervalSince1970])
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
