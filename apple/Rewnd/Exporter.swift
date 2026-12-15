import Foundation
import AVFoundation
import CoreImage
import CoreVideo
import SwiftUI
#if os(iOS)
import Photos
#endif

enum ExportError: LocalizedError, Equatable {
    case noFrames, allRemoved, unreadableFrame, writer(String), cancelled

    var errorDescription: String? {
        switch self {
        case .noFrames: return "This session has no frames to export."
        case .allRemoved: return "Every shot is trimmed or cut out. Restore some to export."
        case .unreadableFrame: return "The first frame of this session couldn't be read."
        case .writer(let m): return "The video couldn't be written: \(m)"
        case .cancelled: return "Export cancelled."
        }
    }
}

/// Session frames → H.264 MP4, through the same pipeline as the preview.
enum Exporter {
    /// Source frame for every output frame. Port of exporter.plan: "fit to length" spreads the
    /// wanted number of frames evenly over the session; "every frame" uses them all.
    static func plan(frames n: Int, export e: ExportSettings) -> [Int] {
        guard n > 0 else { return [] }
        let fps = max(1, e.fps)
        if e.lengthMode == "target" {
            let wanted = max(1, Int((e.targetSeconds * Double(fps)).rounded()))
            return (0..<wanted).map { i in min(n - 1, Int(floor(Double(i) * Double(n) / Double(wanted)))) }
        }
        return Array(0..<n)
    }

    static func outputName(_ e: ExportSettings) -> String {
        let aspect = e.aspect.replacingOccurrences(of: ":", with: "x")
        if e.lengthMode == "target" { return "rewnd_\(aspect)_\(Int(e.targetSeconds.rounded()))s.mp4" }
        return "rewnd_\(aspect)_\(e.fps)fps.mp4"
    }

    /// "120 shots → 30.0 s at 30 fps"
    static func describe(frames n: Int, export e: ExportSettings) -> String {
        let out = plan(frames: n, export: e).count
        let secs = Double(out) / Double(max(1, e.fps)) + (n > 0 ? e.holdEnd : 0)
        return "\(n) shot\(n == 1 ? "" : "s") → \(String(format: "%.1f", secs)) s at \(e.fps) fps"
    }

    private static func bitsPerPixel(_ quality: String) -> Double {
        switch quality {
        case "small": return 0.05
        case "balanced": return 0.09
        default: return 0.15
        }
    }

    static func export(session: Session, look: Look, export e: ExportSettings, overlay: Overlay?,
                       progress: @escaping @Sendable (Double) -> Void,
                       isCancelled: @escaping @Sendable () -> Bool) throws -> URL {
        // The trim and cuts as session.json has them now, whichever screen (or app) saved them.
        session.refresh()
        let all = session.frames()
        guard !all.isEmpty else { throw ExportError.noFrames }
        // Only the kept frames exist as far as the video goes: fit-to-length spreads over them and
        // the stopwatch counts from the first of them, jumping forward across a cut.
        let frames = session.keptFrames(all)
        guard !frames.isEmpty else { throw ExportError.allRemoved }
        let stamps = session.timestamps()
        func time(_ url: URL) -> Double? { Session.frameIndex(url.lastPathComponent).flatMap { stamps[$0] } }
        let t0 = frames.lazy.compactMap(time).first ?? session.started

        guard let first = Renderer.loadFrame(frames[0]) else { throw ExportError.unreadableFrame }
        let oriented = Renderer.shared.orient(first, look).extent.size
        let size = Renderer.outputSize(source: oriented, aspect: e.aspectValue, size: e.size)
        let fps = Int32(max(1, min(120, e.fps)))
        let order = plan(frames: frames.count, export: e)
        let holdFrames = Int((e.holdEnd * Double(fps)).rounded())
        let total = order.count + holdFrames

        let final = session.url.appendingPathComponent(outputName(e))
        let tmp = session.url.appendingPathComponent(".export-\(UUID().uuidString).mp4")
        let writer: AVAssetWriter
        do { writer = try AVAssetWriter(outputURL: tmp, fileType: .mp4) }
        catch { throw ExportError.writer(error.localizedDescription) }
        writer.shouldOptimizeForNetworkUse = true   // moov atom up front: plays and uploads cleanly

        let bitrate = Int(Double(size.width * size.height) * Double(fps) * bitsPerPixel(e.quality))
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: max(1_000_000, bitrate),
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoMaxKeyFrameIntervalKey: Int(fps) * 2,
                AVVideoExpectedSourceFrameRateKey: Int(fps),
            ],
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(size.width),
            kCVPixelBufferHeightKey as String: Int(size.height),
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ])
        guard writer.canAdd(input) else { throw ExportError.writer("unsupported video settings") }
        writer.add(input)
        guard writer.startWriting() else {
            throw ExportError.writer(writer.error?.localizedDescription ?? "couldn't start")
        }
        writer.startSession(atSourceTime: .zero)

        /// AVAssetWriter's network-optimise pass leaves a hidden "<tmp name>.sb-…" working file next
        /// to `tmp`. Removes only this export's own, matched by its unique temporary name.
        func removeScratch() {
            let fm = FileManager.default
            let prefix = tmp.lastPathComponent + ".sb-"
            for name in (try? fm.contentsOfDirectory(atPath: session.url.path)) ?? [] where name.hasPrefix(prefix) {
                try? fm.removeItem(at: session.url.appendingPathComponent(name))
            }
        }
        func removeTemp() {
            try? FileManager.default.removeItem(at: tmp)
            removeScratch()
        }
        func cleanUp() {
            writer.cancelWriting()
            removeTemp()
        }

        var lastIndex = -1
        var lastBuffer: CVPixelBuffer?
        var frameNo: Int64 = 0

        func append(_ pb: CVPixelBuffer) throws {
            while !input.isReadyForMoreMediaData {
                if isCancelled() { throw ExportError.cancelled }
                if writer.status == .failed { throw ExportError.writer(writer.error?.localizedDescription ?? "failed") }
                Thread.sleep(forTimeInterval: 0.002)
            }
            if !adaptor.append(pb, withPresentationTime: CMTime(value: frameNo, timescale: fps)) {
                throw ExportError.writer(writer.error?.localizedDescription ?? "append failed")
            }
            frameNo += 1
            progress(Double(frameNo) / Double(max(1, total)))
        }

        do {
            for idx in order {
                if isCancelled() { throw ExportError.cancelled }
                try autoreleasepool {
                    // Slowing a short session down repeats shots; reuse the rendered frame.
                    if idx == lastIndex, let pb = lastBuffer {
                        try append(pb)
                        return
                    }
                    guard let pool = adaptor.pixelBufferPool else { throw ExportError.writer("no buffer pool") }
                    var out: CVPixelBuffer?
                    CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
                    guard let pb = out else { throw ExportError.writer("out of memory") }
                    let url = frames[idx]
                    if let raw = Renderer.loadFrame(url) {
                        let ts = time(url) ?? t0
                        Renderer.shared.render(raw, look: look, export: e, overlay: overlay,
                                               elapsed: ts - t0, wall: Date(timeIntervalSince1970: ts), into: pb)
                    } else if let prev = lastBuffer {
                        // A damaged JPEG costs one frame, never the whole export.
                        try append(prev)
                        return
                    }
                    lastIndex = idx
                    lastBuffer = pb
                    try append(pb)
                }
            }
            if let pb = lastBuffer {
                for _ in 0..<holdFrames {
                    if isCancelled() { throw ExportError.cancelled }
                    try append(pb)
                }
            }
        } catch {
            cleanUp()
            throw error
        }

        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        guard writer.status == .completed else {
            removeTemp()
            throw ExportError.writer(writer.error?.localizedDescription ?? "didn't finish")
        }
        // Never replace an earlier export: a second "9:16, 30 s" becomes rewnd_9x16_30s_2.mp4.
        let saved = availableURL(for: final)
        do { try FileManager.default.moveItem(at: tmp, to: saved) }
        catch {
            removeTemp()
            throw ExportError.writer(error.localizedDescription)
        }
        removeScratch()
        session.remember(look: look, overlay: overlay ?? session.overlay, export: e)
        return saved
    }

    /// `url` if nothing is there yet, otherwise the first free name_2.mp4, name_3.mp4, …
    static func availableURL(for url: URL) -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return url }
        let dir = url.deletingLastPathComponent()
        let stem = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        var n = 2
        while true {
            let candidate = dir.appendingPathComponent("\(stem)_\(n)").appendingPathExtension(ext)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            n += 1
        }
    }
}

/// Drives one export from the UI: progress, cancel, result.
@MainActor
final class ExportJob: ObservableObject {
    enum State: Equatable { case idle, running, done(URL), failed(String) }

    @Published private(set) var state: State = .idle
    @Published private(set) var progress: Double = 0
    private let cancelFlag = CancelFlag()

    func run(session: Session, look: Look, export: ExportSettings, overlay: Overlay?) {
        guard state != .running else { return }
        state = .running
        progress = 0
        cancelFlag.set(false)
        let flag = cancelFlag
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let url = try Exporter.export(session: session, look: look, export: export, overlay: overlay,
                                              progress: { [weak self] p in Task { @MainActor [weak self] in self?.progress = p } },
                                              isCancelled: { flag.get() })
                await MainActor.run { [weak self] in self?.state = .done(url) }
            } catch ExportError.cancelled {
                await MainActor.run { [weak self] in self?.state = .idle }
            } catch {
                await MainActor.run { [weak self] in self?.state = .failed(error.localizedDescription) }
            }
        }
    }

    func cancel() { cancelFlag.set(true) }
    func reset() { if state != .running { state = .idle } }
}

final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set(_ v: Bool) { lock.lock(); value = v; lock.unlock() }
    func get() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
}

#if os(iOS)
enum PhotosSaver {
    static func save(_ url: URL) async -> Result<Void, Error> {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            return .failure(NSError(domain: "rewnd", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "rewnd isn't allowed to add to Photos. You can change that in Settings › rewnd.",
            ]))
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                _ = PHAssetCreationRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }
            return .success(())
        } catch {
            return .failure(error)
        }
    }
}
#endif
