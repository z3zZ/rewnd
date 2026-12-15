import XCTest
import AVFoundation
@testable import rewnd

/// The exporter honours a session's trim and cuts and only ever reads the frames.
final class ExportTests: SessionTestCase {
    private func settings() -> ExportSettings {
        var e = ExportSettings()
        e.lengthMode = "fps"; e.fps = 24; e.holdEnd = 0; e.size = 0; e.quality = "small"
        return e
    }

    private func export(_ s: Session) throws -> URL {
        try Exporter.export(session: s, look: Look(), export: settings(), overlay: nil, progress: { _ in }, isCancelled: { false })
    }

    private func frameCount(_ url: URL) async throws -> Int {
        let asset = AVURLAsset(url: url)
        let seconds = try await asset.load(.duration).seconds
        return Int((seconds * 24).rounded())
    }

    func testExportUsesKeptFramesAndNeverTouchesSources() async throws {
        let s = try makeSession("a", frames: 24, size: (320, 180),
                                meta: ["edit": ["start": 5, "end": 20, "cuts": [[9, 12]]]])
        let before = snapshot(s.framesDir)
        let log = try Data(contentsOf: s.url.appendingPathComponent("frames.jsonl"))
        let video = try export(s)
        let n = try await frameCount(video)
        XCTAssertEqual(n, 12)   // 5…20 is 16 shots, less the 4 cut
        XCTAssertEqual(snapshot(s.framesDir), before)
        XCTAssertEqual(try Data(contentsOf: s.url.appendingPathComponent("frames.jsonl")), log)
        XCTAssertEqual(FrameEdit.normalise(diskMeta(s)["edit"]).cuts, [9...12], "exporting keeps the edit")
    }

    func testExportReadsATrimSavedThroughAnotherSessionObject() async throws {
        let s = try makeSession("a", frames: 12, size: (320, 180))
        try Session.open(s.url).updateMeta(["edit": FrameEdit().withEnd(6).json])   // the desktop app, say
        let n = try await frameCount(try export(s))
        XCTAssertEqual(n, 6)
    }

    func testUneditedSessionExportsEveryFrame() async throws {
        let s = try makeSession("a", frames: 10, size: (320, 180))
        let n = try await frameCount(try export(s))
        XCTAssertEqual(n, 10)
        XCTAssertNil(diskMeta(s)["edit"], "an export doesn't invent an edit")
    }

    func testExportRefusesWhenEveryFrameIsRemoved() throws {
        let s = try makeSession("a", frames: 6, size: (320, 180), meta: ["edit": ["cuts": [[1, 99]]]])
        XCTAssertThrowsError(try export(s)) { XCTAssertEqual($0 as? ExportError, .allRemoved) }
        XCTAssertTrue(s.videos().isEmpty)
        XCTAssertThrowsError(try export(try makeSession("b"))) { XCTAssertEqual($0 as? ExportError, .noFrames) }
    }

    func testExportingAgainNeverReplacesAVideo() throws {
        let s = try makeSession("a", frames: 6, size: (320, 180))
        let first = try export(s), second = try export(s)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(s.videos().count, 2)
    }
}
