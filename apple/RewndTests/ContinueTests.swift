import XCTest
@testable import rewnd

/// Port of tests/test_continue.py: the session side of carrying on, and the two places the
/// recorder decides whether a folder survives. The camera itself can't run in a test.
final class ContinueTests: SessionTestCase {
    func testDoubleTapFlipsToTheWideCameraFacingTheOtherWay() {
        let cams: [(id: String, front: Bool?, wide: Bool)] = [
            ("ultra", false, false), ("back", false, true), ("selfie", true, true), ("webcam", nil, false)]
        XCTAssertEqual(CameraController.flipTarget(from: "back", among: cams), "selfie")
        XCTAssertEqual(CameraController.flipTarget(from: "selfie", among: cams), "back")
        XCTAssertEqual(CameraController.flipTarget(from: "ultra", among: cams), "selfie")
        XCTAssertNil(CameraController.flipTarget(from: "webcam", among: cams), "a webcam faces neither way")
        XCTAssertNil(CameraController.flipTarget(from: "gone", among: cams))
        XCTAssertNil(CameraController.flipTarget(from: "back", among: [("back", false, true)]), "nothing to flip to")
    }

    func testRecordedSecondsLeavesOutTheGap() throws {
        let s = try makeSession("a", frames: 6, t0: 1000, interval: 10)            // 50 s
        XCTAssertEqual(s.recordedSeconds(), 50, accuracy: 0.001)
        XCTAssertEqual(s.duration(), 50, accuracy: 0.001)
        let (first, _) = try s.beginPart(now: 5000)
        XCTAssertEqual(first, 7)
        try addFrames(s, first: 7, count: 4, t0: 5000, interval: 10)                 // 30 s, an hour later
        XCTAssertEqual(s.partStarts(), [7])
        XCTAssertEqual(s.recordedSeconds(), 80, accuracy: 0.001)
        XCTAssertEqual(s.duration(), 4030, accuracy: 0.001)
        XCTAssertEqual(s.lastShot(), 5030)
    }

    func testPartStartsSkipsBadEntries() throws {
        let s = try makeSession("a", meta: ["parts": [["from_frame": 9], ["from_frame": true], "x", ["from_frame": 1],
                                                      ["from_frame": 4.0], ["from_frame": "7"], ["resumed": 3], ["from_frame": 9]]])
        XCTAssertEqual(s.partStarts(), [4, 9])
        XCTAssertEqual(try makeSession("b").partStarts(), [])
    }

    func testBeginPartKeepsEverythingButATrimEnd() throws {
        let s = try makeSession("a", frames: 5, meta: [
            "title": "Desk", "ended": 1_797_000_040.0, "look": ["mirror": true],
            "edit": ["start": 2, "end": 4, "cuts": [[3, 3]], "note": "kept"],
        ])
        let before = snapshot(s.framesDir)
        let (first, cleared) = try s.beginPart(now: 1_797_009_000.1234)
        XCTAssertEqual(first, 6)
        XCTAssertTrue(cleared)

        let disk = diskMeta(s)
        XCTAssertTrue(disk["ended"] is NSNull)
        XCTAssertEqual(disk["started"] as? Double, 1_797_000_000, "started stays the original start")
        XCTAssertEqual(disk["title"] as? String, "Desk")
        XCTAssertEqual((disk["look"] as? [String: Any])?["mirror"] as? Bool, true)
        let edit = disk["edit"] as! [String: Any]
        XCTAssertTrue(edit["end"] is NSNull)
        XCTAssertEqual(edit["start"] as? Int, 2)
        XCTAssertEqual(edit["note"] as? String, "kept")
        XCTAssertEqual(FrameEdit.normalise(edit).cuts, [3...3])
        let parts = disk["parts"] as! [[String: Any]]
        XCTAssertEqual(parts.count, 1)
        XCTAssertEqual(parts[0]["from_frame"] as? Int, 6)
        XCTAssertEqual(parts[0]["resumed"] as? Double, 1_797_009_000.123)
        XCTAssertEqual(snapshot(s.framesDir), before, "carrying on never touches a frame")

        // A second continuation appends, and with no trim end there is nothing to clear.
        try addFrames(s, first: 6, count: 2, t0: 1_797_009_000)
        let again = try Session.open(s.url).beginPart(now: 1_797_020_000)
        XCTAssertEqual(again.first, 8)
        XCTAssertFalse(again.clearedEnd)
        XCTAssertEqual(Session.open(s.url).partStarts(), [6, 8])
    }

    func testBeginPartNumbersOnFromTheHighestFrameOnDisk() throws {
        let s = try makeSession("a", frames: 3)
        try addFrames(s, first: 40, count: 1, t0: 1_797_000_500)     // a gap in the numbering
        XCTAssertEqual(try s.beginPart().first, 41)
    }

    /// Trap 1 in the hand-off: stopping a continued session before its first new shot.
    func testStoppingNeverDeletesASessionCarriedOnInto() throws {
        let earlier = try makeSession("earlier", frames: 4)
        let before = snapshot(earlier.url.appendingPathComponent("frames"))
        XCTAssertNotNil(Recorder.keepOrDiscard(earlier, createdByThisRun: false))
        XCTAssertNotNil(Recorder.keepOrDiscard(earlier, createdByThisRun: true), "frames mean it stays, whoever made it")
        XCTAssertEqual(snapshot(earlier.url.appendingPathComponent("frames")), before)

        // Even with no frames to be found, a folder this run didn't create is left alone.
        let emptied = try makeSession("emptied")
        XCTAssertNil(Recorder.keepOrDiscard(emptied, createdByThisRun: false))
        XCTAssertTrue(FileManager.default.fileExists(atPath: emptied.url.path))

        // A brand-new session that never got a shot is the only thing removed.
        let fresh = try makeSession("fresh")
        XCTAssertNil(Recorder.keepOrDiscard(fresh, createdByThisRun: true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fresh.url.path))
    }

    /// The library tells the live session from the rest by comparing its copy with the recorder's.
    func testTheSameFolderIsTheSameSessionHoweverItsURLWasBuilt() throws {
        let made = try makeSession("live", frames: 1)
        let asRecorderBuildsIt = Session.open(root.appendingPathComponent("live", isDirectory: true))
        let asAPlainPath = Session.open(URL(fileURLWithPath: root.path + "/live"))
        let scanned = try XCTUnwrap(SessionStore.scan(root).first)
        for other in [asRecorderBuildsIt, asAPlainPath, scanned] {
            XCTAssertEqual(made, other)
            XCTAssertEqual(made.hashValue, other.hashValue)
        }
        XCTAssertNotEqual(made, try makeSession("other", frames: 1))
    }

    func testFindUnfinishedPicksTheMostRecentRecentOne() throws {
        let now = 1_797_100_000.0
        try makeSession("finished", frames: 3, t0: now - 600, meta: ["ended": now - 500])
        try makeSession("old", frames: 3, t0: now - 13 * 3600)
        try makeSession("empty", frames: 0, t0: now - 60)
        try makeSession("older", frames: 3, t0: now - 3 * 3600)
        try makeSession("newest", frames: 3, t0: now - 1800)
        try makeSession(".merging-abcd", frames: 3, t0: now - 10)
        XCTAssertEqual(Recorder.findUnfinished(in: root, now: now)?.url.lastPathComponent, "newest")
    }

    func testNoPromptForFinishedOrOldSessions() throws {
        let now = 1_797_100_000.0
        XCTAssertNil(Recorder.findUnfinished(in: root, now: now))
        try makeSession("finished", frames: 3, t0: now - 600, meta: ["ended": now - 500])
        try makeSession("old", frames: 3, t0: now - 13 * 3600)
        XCTAssertNil(Recorder.findUnfinished(in: root, now: now))
    }

    func testLeaveItMarksTheSessionEndedAtItsLastShot() throws {
        let now = 1_797_100_000.0
        let s = try makeSession("a", frames: 3, t0: now - 600, interval: 10, meta: ["title": "Desk"])
        let before = snapshot(s.framesDir)
        Recorder.leaveUnfinished(s)
        let disk = diskMeta(s)
        XCTAssertEqual(disk["ended"] as? Double, now - 580)
        XCTAssertEqual(disk["title"] as? String, "Desk")
        XCTAssertNil(Recorder.findUnfinished(in: root, now: now), "it never asks again")
        XCTAssertEqual(snapshot(s.framesDir), before)
        // Leaving an already finished session changes nothing.
        Recorder.leaveUnfinished(s)
        XCTAssertEqual(diskMeta(s)["ended"] as? Double, now - 580)
    }
}
