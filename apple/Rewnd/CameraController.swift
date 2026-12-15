import AVFoundation
import CoreImage
import Combine

struct CameraInfo: Identifiable, Hashable {
    let id: String
    let name: String
}

/// Keeps one camera stream open for the whole session and always holds its newest frame.
/// The recorder takes that frame on every tick; the preview pulls it a few times a second.
final class CameraController: NSObject, ObservableObject, @unchecked Sendable {
    enum Status: Equatable {
        case idle, starting, running
        case denied
        case noCamera
        case disconnected(String)
        case failed(String)
    }

    @Published private(set) var cameras: [CameraInfo] = []
    @Published private(set) var current: CameraInfo?
    @Published private(set) var status: Status = .idle
    @Published private(set) var frameSize: CGSize = .zero
    @Published private(set) var canLock = false
    @Published private(set) var exposureBiasRange: ClosedRange<Float>? = nil
    /// Camera zoom, 1 = the lens's full view. `zoomRange` is nil where the camera can't zoom (the Mac).
    @Published private(set) var zoom: Double = 1
    @Published private(set) var zoomRange: ClosedRange<Double>? = nil

    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "dev.rewnd.camera.session")
    private let videoQueue = DispatchQueue(label: "dev.rewnd.camera.video", qos: .userInitiated)
    private let output = AVCaptureVideoDataOutput()
    private var input: AVCaptureDeviceInput?
    private var wantedID: String?
    private var observers: [NSObjectProtocol] = []

    private let frameLock = NSLock()
    private var _latest: CIImage?
    private var _latestAt: Date = .distantPast
    private var lastSize: CGSize = .zero   // video queue only

    #if os(iOS)
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?
    private var recordingLock = false     // session queue: a recording keeps one orientation throughout
    private var userLock = false          // session queue: the lock button on the record screen
    private var rotationLocked: Bool { recordingLock || userLock }
    private var _mirrorFrames = false     // guarded by frameLock: the front camera shows a mirror image
    #endif

    override init() {
        super.init()
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: AVCaptureDevice.wasConnectedNotification, object: nil, queue: nil) { [weak self] note in
            self?.deviceConnected(note.object as? AVCaptureDevice)
        })
        observers.append(nc.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: nil) { [weak self] note in
            self?.deviceDisconnected(note.object as? AVCaptureDevice)
        })
        observers.append(nc.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] _ in
            // A runtime error (USB hiccup, media services reset) usually clears on a restart.
            self?.sessionQueue.asyncAfter(deadline: .now() + 1) { self?.configure() }
        })
        #if os(iOS)
        observers.append(nc.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: nil) { [weak self] _ in
            self?.sessionQueue.async { if self?.session.isRunning == false { self?.session.startRunning() } }
        })
        #endif
    }

    deinit {
        for o in observers { NotificationCenter.default.removeObserver(o) }
    }

    /// The newest frame from the camera, and how old it is.
    var latest: (image: CIImage, age: TimeInterval)? {
        frameLock.lock(); defer { frameLock.unlock() }
        guard let img = _latest else { return nil }
        return (img, Date().timeIntervalSince(_latestAt))
    }

    // MARK: lifecycle

    func start(cameraID: String?) {
        wantedID = cameraID
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            sessionQueue.async { self.configure() }
        case .notDetermined:
            publish(status: .starting)
            AVCaptureDevice.requestAccess(for: .video) { granted in
                if granted { self.sessionQueue.async { self.configure() } }
                else { self.publish(status: .denied) }
            }
        default:
            publish(status: .denied)
        }
    }

    func select(_ id: String) {
        wantedID = id
        sessionQueue.async { self.configure() }
    }

    func stop() {
        sessionQueue.async {
            if self.session.isRunning { self.session.stopRunning() }
            self.publish(status: .idle)
        }
    }

    static func discover() -> [AVCaptureDevice] {
        #if os(macOS)
        let types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .external, .continuityCamera]
        #else
        let types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .builtInUltraWideCamera, .external]
        #endif
        return AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified).devices
    }

    /// The camera a double-tap flips to: the one facing the other way, the wide lens if there's a
    /// choice. Nil when the current camera faces neither way (a webcam) or nothing faces the other.
    static func flipTarget(from current: String, among cameras: [(id: String, front: Bool?, wide: Bool)]) -> String? {
        guard let front = cameras.first(where: { $0.id == current })?.front else { return nil }
        let others = cameras.filter { $0.front == !front }
        return (others.first(where: \.wide) ?? others.first)?.id
    }

    static func flipTarget(from current: String) -> String? {
        flipTarget(from: current, among: discover().map {
            (id: $0.uniqueID, front: $0.position == .front ? true : $0.position == .back ? false : nil,
             wide: $0.deviceType == .builtInWideAngleCamera)
        })
    }

    private func configure() {
        let devices = Self.discover()
        let infos = devices.map { CameraInfo(id: $0.uniqueID, name: $0.localizedName) }
        DispatchQueue.main.async { self.cameras = infos }

        let device = devices.first { $0.uniqueID == wantedID } ?? Self.preferredDefault(devices)
        guard let device else {
            publish(status: .noCamera)
            return
        }
        if input?.device.uniqueID == device.uniqueID, session.isRunning {
            publish(status: .running)
            return
        }

        publish(status: .starting)
        session.beginConfiguration()
        if let old = input { session.removeInput(old); input = nil }
        do {
            let newInput = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(newInput) else { throw CameraError.cannotAdd }
            session.addInput(newInput)
            input = newInput
        } catch {
            session.commitConfiguration()
            publish(status: .failed("Couldn't open \(device.localizedName)."))
            return
        }

        for preset in [AVCaptureSession.Preset.hd4K3840x2160, .hd1920x1080, .high] where session.canSetSessionPreset(preset) {
            session.sessionPreset = preset
            break
        }

        if !session.outputs.contains(output) {
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: videoQueue)
            if session.canAddOutput(output) { session.addOutput(output) }
        }
        session.commitConfiguration()

        #if os(iOS)
        // Mirroring is done on the frame itself (see captureOutput), so it can't interact with the
        // rotation the connection applies.
        if let conn = output.connection(with: .video), conn.isVideoMirroringSupported {
            conn.automaticallyAdjustsVideoMirroring = false
            conn.isVideoMirrored = false
        }
        frameLock.lock(); _mirrorFrames = device.position == .front; frameLock.unlock()
        setUpRotation(for: device)
        #endif

        let info = CameraInfo(id: device.uniqueID, name: device.localizedName)
        let lockable = device.isFocusModeSupported(.locked) || device.isExposureModeSupported(.locked)
        #if os(iOS)
        let biasRange: ClosedRange<Float>? = max(-3, device.minExposureTargetBias)...min(3, device.maxExposureTargetBias)
        // Past about 10× the picture is all digital blow-up.
        let maxZoom = Double(min(device.maxAvailableVideoZoomFactor, 10))
        let zooms: ClosedRange<Double>? = maxZoom > 1.01 ? 1...maxZoom : nil
        let zoomNow = Double(device.videoZoomFactor)
        #else
        let biasRange: ClosedRange<Float>? = nil
        let zooms: ClosedRange<Double>? = nil
        let zoomNow = 1.0
        #endif
        DispatchQueue.main.async {
            self.current = info
            self.canLock = lockable
            self.exposureBiasRange = biasRange
            self.zoomRange = zooms
            self.zoom = zoomNow
        }

        frameLock.lock(); _latest = nil; frameLock.unlock()
        if !session.isRunning { session.startRunning() }
        publish(status: session.isRunning ? .running : .failed("The camera didn't start."))
    }

    private static func preferredDefault(_ devices: [AVCaptureDevice]) -> AVCaptureDevice? {
        #if os(iOS)
        // The back wide camera is the better timelapse lens on a phone.
        if let back = devices.first(where: { $0.position == .back && $0.deviceType == .builtInWideAngleCamera }) { return back }
        #else
        // On a Mac, a plugged-in webcam is usually the one pointed at the desk.
        if let ext = devices.first(where: { $0.deviceType == .external }) { return ext }
        #endif
        return AVCaptureDevice.default(for: .video) ?? devices.first
    }

    private func publish(status: Status) {
        DispatchQueue.main.async { self.status = status }
    }

    // MARK: connect / disconnect

    private func deviceConnected(_ device: AVCaptureDevice?) {
        sessionQueue.async {
            // Our camera came back (or any camera appeared while we had none): pick it up again.
            if device?.uniqueID == self.wantedID || self.input == nil { self.input = nil; self.configure() }
            else {
                let infos = Self.discover().map { CameraInfo(id: $0.uniqueID, name: $0.localizedName) }
                DispatchQueue.main.async { self.cameras = infos }
            }
        }
    }

    private func deviceDisconnected(_ device: AVCaptureDevice?) {
        sessionQueue.async {
            let infos = Self.discover().map { CameraInfo(id: $0.uniqueID, name: $0.localizedName) }
            DispatchQueue.main.async { self.cameras = infos }
            if let d = device, d.uniqueID == self.input?.device.uniqueID {
                self.session.beginConfiguration()
                if let i = self.input { self.session.removeInput(i) }
                self.session.commitConfiguration()
                self.input = nil
                self.publish(status: .disconnected("\(d.localizedName) disconnected. Waiting for it to come back…"))
            }
        }
    }

    // MARK: camera controls

    /// Lock focus and exposure where they are, so the shot stops pulsing in and out.
    func setLocked(_ locked: Bool) {
        sessionQueue.async {
            guard let d = self.input?.device else { return }
            do {
                try d.lockForConfiguration()
                defer { d.unlockForConfiguration() }
                if locked {
                    if d.isFocusModeSupported(.locked) { d.focusMode = .locked }
                    if d.isExposureModeSupported(.locked) { d.exposureMode = .locked }
                } else {
                    if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
                    if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
                }
            } catch {}
        }
    }

    /// Brighter or darker than the camera's auto exposure, in stops (iOS cameras only).
    func setExposureBias(_ stops: Double) {
        #if os(iOS)
        sessionQueue.async {
            guard let d = self.input?.device else { return }
            let v = Float(stops).clamped(to: d.minExposureTargetBias...d.maxExposureTargetBias)
            do {
                try d.lockForConfiguration()
                d.setExposureTargetBias(v, completionHandler: nil)
                d.unlockForConfiguration()
            } catch {}
        }
        #endif
    }

    /// Zoom the camera itself, so the saved shots are zoomed too (iOS cameras only).
    func setZoom(_ factor: Double) {
        #if os(iOS)
        sessionQueue.async {
            guard let d = self.input?.device else { return }
            let top = min(d.maxAvailableVideoZoomFactor, 10)
            let v = CGFloat(factor).clamped(to: d.minAvailableVideoZoomFactor...max(d.minAvailableVideoZoomFactor, top))
            do {
                try d.lockForConfiguration()
                d.videoZoomFactor = v
                d.unlockForConfiguration()
                DispatchQueue.main.async { self.zoom = Double(v) }
            } catch {}
        }
        #endif
    }

    // MARK: orientation (iOS)

    /// Freeze the frame orientation while recording, so turning the phone doesn't flip shots.
    func lockOrientation(_ locked: Bool) {
        #if os(iOS)
        sessionQueue.async {
            self.recordingLock = locked
            self.catchUpRotation()
        }
        #endif
    }

    /// The lock button: keep the picture the way it is now, however the phone is turned.
    func setOrientationLock(_ locked: Bool) {
        #if os(iOS)
        sessionQueue.async {
            self.userLock = locked
            self.catchUpRotation()
        }
        #endif
    }

    #if os(iOS)
    private func setUpRotation(for device: AVCaptureDevice) {
        rotationObservation = nil
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
        rotationCoordinator = coordinator
        applyRotation(coordinator.videoRotationAngleForHorizonLevelCapture, force: true)
        rotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.new]) { [weak self] c, _ in
            let angle = c.videoRotationAngleForHorizonLevelCapture
            self?.sessionQueue.async { self?.applyRotation(angle) }
        }
    }

    /// A camera that has just been opened always starts level (`force`), even while locked.
    private func applyRotation(_ angle: CGFloat, force: Bool = false) {
        guard force || !rotationLocked, let conn = output.connection(with: .video),
              conn.isVideoRotationAngleSupported(angle) else { return }
        conn.videoRotationAngle = angle
    }

    /// After a lock is released, turn the picture to the way the phone is held now.
    private func catchUpRotation() {
        if !rotationLocked, let c = rotationCoordinator { applyRotation(c.videoRotationAngleForHorizonLevelCapture) }
    }
    #endif

    enum CameraError: Error { case cannotAdd }
}

extension CameraController: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        var img = CIImage(cvPixelBuffer: pb)
        let size = img.extent.size
        frameLock.lock()
        #if os(iOS)
        // A selfie camera should behave like a mirror: what you see is what gets saved.
        if _mirrorFrames { img = img.oriented(.upMirrored).normalized() }
        #endif
        _latest = img
        _latestAt = Date()
        frameLock.unlock()
        if size != lastSize {
            lastSize = size
            DispatchQueue.main.async { self.frameSize = size }
        }
    }
}

extension Comparable {
    func clamped(to r: ClosedRange<Self>) -> Self { min(max(self, r.lowerBound), r.upperBound) }
}
