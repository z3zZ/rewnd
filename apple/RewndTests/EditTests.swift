import XCTest
@testable import rewnd

/// Port of tests/test_edit.py: the cases that don't need the desktop export dialog.
final class EditTests: SessionTestCase {
    private func cuts(_ e: FrameEdit) -> [[Int]] { e.cuts.map { [$0.lowerBound, $0.upperBound] } }

    func testMissingOrGarbledEditMeansEveryFrame() {
        let bad: [Any?] = [nil, "nope", 7, [1, 2], ["start": "x", "end": [], "cuts": "no"],
                           ["start": true, "end": false, "cuts": [true, [1], [1, 2, 3], ["a", 2], NSNull()]],
                           ["start": 2.5, "end": -3, "cuts": [[-9, -2], 0]]]
        for raw in bad {
            let e = FrameEdit.normalise(raw)
            XCTAssertTrue(e.isEmpty, "\(String(describing: raw))")
            let keep = e.keeper()
            XCTAssertTrue((1...50).allSatisfy { keep($0) })
        }
        XCTAssertTrue(FrameEdit().keeper()(nil))
    }

    func testNormaliseSwapsClampsAndMerges() {
        let e = FrameEdit.normalise(["start": 90, "end": 10.0,
                                     "cuts": [[30, 20], [25, 40], [41, 45], 60, [-5, 3], [70, 70]]])
        XCTAssertEqual(e.start, 10)
        XCTAssertEqual(e.end, 90)
        XCTAssertEqual(cuts(e), [[1, 3], [20, 45], [60, 60], [70, 70]])
        XCTAssertNil(FrameEdit.normalise(["start": 1]).start, "starting at frame 1 is no trim")
        XCTAssertEqual(FrameEdit.merge([5...9, 8...12, 13...14]), [5...14])
    }

    func testParseAndFormatRangesRoundTrip() throws {
        XCTAssertEqual(try FrameEdit.parseRanges("120-180, 400, 950-", last: 1000), [120...180, 400...400, 950...1000])
        XCTAssertEqual(try FrameEdit.parseRanges("  "), [])
        XCTAssertEqual(try FrameEdit.parseRanges("-5; 10 – 12  20..22 30 to 31 41-40", last: 99),
                       [1...5, 10...12, 20...22, 30...31, 40...41])
        XCTAssertEqual(try FrameEdit.parseRanges("3-6, 5-9, 10"), [3...10])
        for bad in ["abc", "1-2-3", "-", "12x", "0", "5-0", "99999999999999999999999"] {
            XCTAssertThrowsError(try FrameEdit.parseRanges(bad, last: 50), bad)
        }
        XCTAssertThrowsError(try FrameEdit.parseRanges("40-60", last: 50)) {
            XCTAssertEqual($0.localizedDescription, "There's no shot 60. The last is 50")
        }
        XCTAssertThrowsError(try FrameEdit.parseRanges("40-"), "an open end needs to know the last frame")
        for cuts in [[], [1...1], [3...9, 12...12, 100...2000]] as [[ClosedRange<Int>]] {
            XCTAssertEqual(try FrameEdit.parseRanges(FrameEdit.formatRanges(cuts)), cuts)
        }
        XCTAssertEqual(FrameEdit.formatRanges([400...400, 120...180]), "120-180, 400")
    }

    func testTypedCutsReplaceTheCutsAndKeepTheTrim() {
        let e = FrameEdit(start: 5, end: 90, cuts: [10...12]).withCuts([45...50, 30...44])
        XCTAssertEqual(e.start, 5)
        XCTAssertEqual(e.end, 90)
        XCTAssertEqual(cuts(e), [[30, 50]])
        XCTAssertTrue(FrameEdit(cuts: [10...12]).withCuts([]).isEmpty)
    }

    func testJSONRoundTripsThroughSessionJSON() throws {
        let e = FrameEdit.normalise(["start": 40, "end": 560, "cuts": [[200, 260]]])
        let data = try JSONSerialization.data(withJSONObject: ["edit": e.json])
        let back = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        XCTAssertEqual(FrameEdit.normalise(back["edit"]), e)
        let empty = try JSONSerialization.data(withJSONObject: FrameEdit().json, options: [.sortedKeys])
        XCTAssertEqual(String(data: empty, encoding: .utf8), #"{"cuts":[],"end":null,"start":null}"#)
    }

    func testKeeperTrimAndCuts() {
        let e = FrameEdit.normalise(["start": 5, "end": 20, "cuts": [[8, 10], [15, 15]]])
        let keep = e.keeper()
        XCTAssertEqual((1...25).filter { keep($0) }, [5, 6, 7, 11, 12, 13, 14, 16, 17, 18, 19, 20])
        XCTAssertTrue(keep(nil), "a frame without a number is always kept")
        XCTAssertEqual(e.keptMask([4, 5, nil, 9]), [false, true, true, false])
        XCTAssertEqual(FrameEdit.runs([true, false, false, true, false]), [1...2, 4...4])
        XCTAssertEqual(FrameEdit.runs([true, false, true], value: true), [0...0, 2...2])
        // A null end keeps frames that arrive later, as in a session still recording.
        let open = FrameEdit.normalise(["start": 3]).keeper()
        XCTAssertTrue(open(1_000_000))
    }

    func testKeptSecondsLeavesOutTheTimeACutSkipped() {
        let numbers: [Int?] = [1, 2, 3, 4, 5, 6]
        let stamps = Dictionary(uniqueKeysWithValues: (1...6).map { ($0, Double($0) * 10) })
        let e = FrameEdit.normalise(["cuts": [[3, 4]]])
        XCTAssertEqual(FrameEdit.keptSeconds(numbers, stamps: stamps, mask: e.keptMask(numbers)), 20)
        XCTAssertEqual(FrameEdit.keptSeconds(numbers, stamps: stamps, mask: FrameEdit().keptMask(numbers)), 50)
    }

    func testTrimHelpersNeverLeaveAReversedTrim() {
        var e = FrameEdit().withStart(50).withEnd(100)
        XCTAssertEqual([e.start, e.end], [50, 100])
        e = e.withStart(150)
        XCTAssertEqual(e.start, 150); XCTAssertNil(e.end, "a start past the end clears the end")
        e = e.withEnd(120)
        XCTAssertEqual(e.end, 120); XCTAssertNil(e.start, "an end before the start clears the start")
        e = e.withCut(30, 20).withCut(25, 40).withCut(60, 60)
        XCTAssertEqual(cuts(e), [[20, 40], [60, 60]])
        XCTAssertEqual(cuts(e.withoutCut(0)), [[60, 60]])
        XCTAssertEqual(e.withoutCut(9), e)
        XCTAssertNil(e.withStart(nil).start)
        XCTAssertNil(e.withStart(1).start)
    }

    func testKeptFrames() throws {
        let s = try makeSession("a", frames: 10, meta: ["edit": ["start": 3, "end": 9, "cuts": [[5, 6]]]])
        XCTAssertEqual(numbers(s.frames()), Array(1...10))
        XCTAssertEqual(numbers(s.keptFrames()), [3, 4, 7, 8, 9])
        let plain = try makeSession("b", frames: 4)
        XCTAssertEqual(numbers(plain.keptFrames()), [1, 2, 3, 4])
        let garbled = try makeSession("c", frames: 4, meta: ["edit": "oops"])
        XCTAssertEqual(numbers(garbled.keptFrames()), [1, 2, 3, 4])
    }

    /// Trap 2 in the hand-off: two Session objects for one folder must not overwrite each other.
    func testEditSurvivesAnotherSessionObjectSaving() throws {
        let recorder = try makeSession("a", frames: 6)       // the one the recorder holds
        let library = Session.open(recorder.url)             // the one a screen opened later
        try library.updateMeta(["edit": FrameEdit().withStart(3).json])
        library.rename("Desk build")
        try recorder.updateMeta(["ended": 1_797_000_100.0])   // what stop() does

        let disk = diskMeta(recorder)
        XCTAssertEqual(disk["title"] as? String, "Desk build")
        XCTAssertEqual(FrameEdit.normalise(disk["edit"]).start, 3)
        XCTAssertEqual(disk["ended"] as? Double, 1_797_000_100.0)
        XCTAssertEqual(disk["interval"] as? Double, 10, "keys nobody changed are still there")
        // and each object has caught up with the other's keys
        XCTAssertEqual(recorder.edit.start, 3)
        XCTAssertEqual(recorder.title, "Desk build")
        let other = Session.open(recorder.url)
        other.refresh()
        XCTAssertTrue(other.hasEnded)
    }

    func testUpdateMetaKeepsUnknownKeysAndWritesNull() throws {
        let s = try makeSession("a", meta: ["exposure_schedule": ["a": 1], "merged_from": [["name": "x"]], "ended": 5.0])
        try s.updateMeta(["ended": nil, "title": "t"])
        let disk = diskMeta(s)
        XCTAssertTrue(disk["ended"] is NSNull)
        XCTAssertNotNil(disk["exposure_schedule"])
        XCTAssertNotNil(disk["merged_from"])
        XCTAssertFalse(s.hasEnded)
    }

    func testPlanAndDescribeOnAnEditedSession() throws {
        let s = try makeSession("a", frames: 20, meta: ["edit": ["start": 6, "cuts": [[11, 15]]]])
        let kept = s.keptFrames()
        XCTAssertEqual(kept.count, 10)
        var e = ExportSettings()
        e.lengthMode = "fps"
        XCTAssertEqual(Exporter.plan(frames: kept.count, export: e), Array(0..<10))
        e.lengthMode = "target"; e.targetSeconds = 1; e.fps = 5
        XCTAssertEqual(Exporter.plan(frames: kept.count, export: e), [0, 2, 4, 6, 8])
        XCTAssertTrue(Exporter.describe(frames: kept.count, export: e).hasPrefix("10 shots"))
    }
}
