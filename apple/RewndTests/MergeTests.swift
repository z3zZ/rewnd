import XCTest
@testable import rewnd

/// Port of tests/test_merge.py: the cases that don't need the desktop dialog or its Recycle Bin.
final class MergeTests: SessionTestCase {
    let t0 = 1_797_000_000.0

    override func tearDownWithError() throws {
        Merge.freeSpaceOverride = nil
        Merge.copyFile = { try FileManager.default.copyItem(at: $0, to: $1) }
        try super.tearDownWithError()
    }

    private func log(_ s: Session) -> [[String: Any]] {
        let text = (try? String(contentsOf: s.url.appendingPathComponent("frames.jsonl"), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").map { try! JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
    }

    private func times(_ s: Session) -> [Double] { log(s).compactMap { ($0["t"] as? NSNumber)?.doubleValue } }

    private func bytes(_ frames: [URL]) -> [Data] { frames.map { try! Data(contentsOf: $0) } }

    /// Replace a session's frames.jsonl with these lines, as written.
    private func writeLog(_ s: Session, _ lines: [String]) throws {
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: s.url.appendingPathComponent("frames.jsonl"))
    }

    private func names(_ sessions: [Session]) -> [String] { sessions.map(\.url.lastPathComponent) }

    private func failure(_ body: () throws -> Void) -> MergeError? {
        do { try body() } catch let e as MergeError { return e } catch { XCTFail("not a MergeError: \(error)") }
        return nil
    }

    private func two() throws -> (Session, Session) {
        (try makeSession("a", frames: 5, t0: t0), try makeSession("b", frames: 4, t0: t0 + 3600))
    }

    // MARK: plan

    func testPlanOrdersTotalsAndWarns() throws {
        let late = try makeSession("late", frames: 3, t0: t0 + 2 * 3600 + 630, interval: 30, size: (64, 36))
        let early = try makeSession("early", frames: 4, t0: t0, interval: 10, meta: ["title": "Early"])
        let empty = try makeSession("empty", t0: t0 + 99, meta: ["title": "Nothing"])
        try Data(count: 1000).write(to: late.url.appendingPathComponent("rewnd_9x16_30s.mp4"))
        let p = try Merge.plan([late, empty, early], root: root)
        XCTAssertEqual(p.rows.map(\.name), ["early", "late"])
        XCTAssertEqual(p.frames, 7)
        XCTAssertEqual(p.rows.map(\.frames), [4, 3])
        XCTAssertEqual(p.rows[0].first, t0)
        XCTAssertEqual(p.rows[0].last, t0 + 30)
        XCTAssertEqual(p.first, t0)
        XCTAssertEqual(p.last, t0 + 2 * 3600 + 630 + 60)
        XCTAssertEqual(p.rows[0].frameSize, CGSize(width: 32, height: 18))
        XCTAssertEqual(p.rows[1].frameSize, CGSize(width: 64, height: 36))
        XCTAssertEqual(p.rows.map(\.interval), [10, 30])
        XCTAssertEqual(p.rows[0].title, "Early")
        XCTAssertEqual(p.videos, 1)
        XCTAssertEqual(p.edits, 0)
        let fileBytes = (early.frames() + late.frames()).reduce(Int64(0)) {
            $0 + ((try! FileManager.default.attributesOfItem(atPath: $1.path))[.size] as! NSNumber).int64Value
        }
        XCTAssertEqual(p.frameBytes, fileBytes)
        XCTAssertGreaterThan(p.bytesNeeded, p.frameBytes + Merge.spaceMargin)
        XCTAssertTrue(p.enoughSpace)
        XCTAssertGreaterThan(p.free ?? 0, 0)
        XCTAssertEqual(names(p.skipped), ["empty"])
        XCTAssertFalse(p.interleaved)
        let text = p.warnings.joined(separator: " ")
        XCTAssertTrue(text.contains("The sessions have different frame sizes (32×18, 64×36). The video will scale them to match."), text)
        XCTAssertTrue(text.contains("(every 10s, every 30s), so the parts will play at different speeds."), text)
        XCTAssertTrue(text.contains("There's 2h 10m between “Early” and"), text)        // t0+30 -> t0+2h10m30s
        XCTAssertTrue(text.contains("The stopwatch will jump forward by 2h 10m."), text)
        XCTAssertTrue(text.contains("“Nothing” has no frames, so it's skipped."), text)
        XCTAssertFalse(text.contains("overlap"))
        XCTAssertFalse(text.contains("free space"))

        // A sessions folder that doesn't exist yet is checked on the nearest folder that does.
        XCTAssertNotNil(try Merge.plan([late, early], root: root.appendingPathComponent("not/yet")).free)
        XCTAssertNil(try Merge.plan([late, early], root: nil).free)
    }

    func testPlanNoGapWarningUnderAMinuteAndOverlapWarning() throws {
        let a = try makeSession("a", frames: 3, t0: t0)
        let b = try makeSession("b", frames: 3, t0: t0 + 20 + 50)       // 50 s after a's last frame
        XCTAssertEqual(try Merge.plan([a, b], root: nil).warnings, [])
        let c = try makeSession("c", frames: 3, t0: t0 + 5, meta: ["edit": ["cuts": [[2, 2]]]])   // inside a's time
        let p = try Merge.plan([a, c], root: nil)
        XCTAssertTrue(p.interleaved)
        XCTAssertEqual(p.edits, 1)
        XCTAssertEqual(p.warnings, ["Some sessions overlap in time, so their frames will be interleaved by capture time. "
                                    + "Their trims and cuts can't be carried over."])
    }

    func testRefusesFewerThanTwoWithFrames() throws {
        let a = try makeSession("a", frames: 3, t0: t0)
        let e = try makeSession("e", t0: t0)
        let before = snapshot(root)
        for bad in [[], [a], [a, e], [a, Session.open(a.url)]] {
            guard case .tooFew = failure({ _ = try Merge.plan(bad, root: root) }) else { return XCTFail("plan \(names(bad))") }
            guard case .tooFew = failure({ _ = try Merge.merge(bad, root: root) }) else { return XCTFail("merge \(names(bad))") }
        }
        XCTAssertEqual(snapshot(root), before)
        XCTAssertEqual(MergeError.tooFew.errorDescription, "Pick at least two sessions that have frames to merge.")
    }

    // MARK: the merge

    func testMergeTwoCopiesRenumbersAndKeepsSources() throws {
        let b = try makeSession("b", frames: 4, t0: t0 + 3600, interval: 20, meta: ["ended": t0 + 9999])
        try writeLog(b, (1...4).map { #"{"i": \#($0), "t": \#(t0 + 3600 + Double($0 - 1) * 20)\#($0 == 2 ? #", "ev": 0.25"# : "")}"# })
        try Data(count: 1000).write(to: b.url.appendingPathComponent("rewnd_9x16_30s.mp4"))
        let ta = 1_796_996_400.755
        let a = try makeSession("a", frames: 5, t0: ta, meta: ["title": "Desk build", "look": ["mirror": true, "contrast": 1.2]])
        try writeLog(a, (1...5).map { String(format: #"{"i": %d, "t": %.3f%@}"#, $0, ta + Double($0 - 1) * 10,
                                               $0 == 5 ? #", "ev": -0.5"# : "") })
        let before = (snapshot(a.url), snapshot(b.url))
        var calls: [(Int, Int)] = []
        let (m, notes) = try Merge.merge([b, a], root: root, progress: { calls.append(($0, $1)) })
        XCTAssertEqual(snapshot(a.url), before.0, "a source is never changed")
        XCTAssertEqual(snapshot(b.url), before.1, "a source is never changed")
        XCTAssertEqual(calls.last?.0, 9)
        XCTAssertEqual(calls.last?.1, 9)

        XCTAssertEqual(m.frames().map(\.lastPathComponent), (1...9).map(Session.frameName))
        XCTAssertEqual(bytes(m.frames()), bytes(a.frames() + b.frames()))
        let recs = log(m)
        XCTAssertEqual(recs.map { $0["i"] as? Int }, Array(1...9))
        XCTAssertEqual(times(m), times(a) + times(b))
        XCTAssertEqual(recs[4]["ev"] as? Double, -0.5)
        XCTAssertEqual(recs[6]["ev"] as? Double, 0.25)
        XCTAssertEqual(recs.filter { $0["ev"] != nil }.count, 2)
        let raw = try String(contentsOf: m.url.appendingPathComponent("frames.jsonl"), encoding: .utf8)
        XCTAssertTrue(raw.hasPrefix(#"{"i": 1, "t": 1796996400.755}"# + "\n"), "times are copied, not reformatted: \(raw)")
        XCTAssertTrue(raw.contains(#"{"i": 5, "t": 1796996440.755, "ev": -0.5}"#), raw)
        XCTAssertTrue(raw.contains(#"{"i": 6, "t": 1797003600.0}"#), raw)
        XCTAssertTrue(raw.contains(#"{"i": 7, "t": 1797003620.0, "ev": 0.25}"#), raw)

        let meta = diskMeta(m)
        XCTAssertEqual(meta["title"] as? String, "Desk build")
        XCTAssertEqual(meta["started"] as? Double, ta)
        XCTAssertEqual(meta["ended"] as? Double, t0 + 9999)
        XCTAssertEqual(meta["interval"] as? Double, 10, "settings come from the earliest session")
        XCTAssertEqual((meta["look"] as? [String: Any])?["mirror"] as? Bool, true)
        let mergedFrom = meta["merged_from"] as! [[String: Any]]
        XCTAssertEqual(mergedFrom.map { $0["name"] as? String }, ["a", "b"])
        XCTAssertEqual(mergedFrom.map { $0["frames"] as? Int }, [5, 4])
        XCTAssertEqual(mergedFrom.map { $0["started"] as? Double }, [ta, t0 + 3600])
        let parts = meta["parts"] as! [[String: Any]]
        XCTAssertEqual(parts.count, 1)
        XCTAssertEqual(parts[0]["resumed"] as? Double, t0 + 3600)
        XCTAssertEqual(parts[0]["from_frame"] as? Int, 6)
        XCTAssertNil(meta["edit"])
        XCTAssertEqual(m.videos(), [], "exported videos aren't copied")
        XCTAssertTrue(m.url.lastPathComponent.hasSuffix("_merged"))
        XCTAssertEqual(m.url.deletingLastPathComponent().standardizedFileURL, root.standardizedFileURL)
        XCTAssertEqual(notes, [])
        XCTAssertEqual(Set(names(SessionStore.scan(root))), ["a", "b", m.url.lastPathComponent])
        let json = try String(contentsOf: m.url.appendingPathComponent("session.json"), encoding: .utf8)
        XCTAssertTrue(json.hasPrefix("{\n"), "pretty-printed like the rest of the app")
    }

    func testMergedFolderIsNamedAfterTheEarliestStart() throws {
        let (a, b) = try two()
        let first = try Merge.merge([a, b], root: root).session
        let second = try Merge.merge([b, a], root: root).session
        let stem = Fmt.folderName.string(from: Date(timeIntervalSince1970: t0)) + "_merged"
        XCTAssertEqual(first.url.lastPathComponent, stem)
        XCTAssertEqual(second.url.lastPathComponent, stem + "_2")
    }

    func testMergeThreeAndCustomTitle() throws {
        let c = try makeSession("c", frames: 2, t0: t0 + 7200)
        let a = try makeSession("a", frames: 3, t0: t0)
        let b = try makeSession("b", frames: 4, t0: t0 + 3600, meta: ["title": "Not first"])
        let m = try Merge.merge([c, b, a], root: root, title: "  Whole day  ").session
        XCTAssertEqual(diskMeta(m)["title"] as? String, "Whole day")
        XCTAssertEqual(m.frames().count, 9)
        XCTAssertEqual(times(m), (times(a) + times(b) + times(c)).sorted())
        let parts = diskMeta(m)["parts"] as! [[String: Any]]
        XCTAssertEqual(parts.map { $0["from_frame"] as? Int }, [4, 8])
        XCTAssertEqual(parts.map { $0["resumed"] as? Double }, [t0 + 3600, t0 + 7200])
        let m2 = try Merge.merge([b, c], root: root).session
        XCTAssertEqual(diskMeta(m2)["title"] as? String, "Not first")
        XCTAssertNotEqual(m2.url, m.url)
        let m3 = try Merge.merge([a, c], root: root, title: "   ").session
        XCTAssertEqual(diskMeta(m3)["title"] as? String, "", "the first session has no name: the date title shows")
    }

    func testInterleavedOrdersByTimeAndDropsEdits() throws {
        let a = try makeSession("a", frames: 4, t0: t0, interval: 10, meta: ["edit": ["start": 2]])
        let b = try makeSession("b", frames: 4, t0: t0 + 5, interval: 10)
        let before = snapshot(a.url)
        let (m, notes) = try Merge.merge([a, b], root: root)
        XCTAssertEqual(times(m), (0..<8).map { t0 + Double($0) * 5 })
        let expected = zip(a.frames(), b.frames()).flatMap { [$0, $1] }   // a, b, a, b ...
        XCTAssertEqual(bytes(m.frames()), bytes(expected))
        let meta = diskMeta(m)
        XCTAssertNil(meta["parts"])
        XCTAssertNil(meta["edit"])
        XCTAssertEqual(notes.count, 1)
        XCTAssertTrue(notes[0].contains("weren't carried over"), notes[0])
        let recorded = (meta["merged_from"] as! [[String: Any]])[0]["edit"] as? [String: Any]
        XCTAssertEqual(FrameEdit.normalise(recorded).start, 2, "recorded, not lost")
        XCTAssertEqual(snapshot(a.url), before)
    }

    func testTiesAndMissingTimestampsKeepSessionOrder() throws {
        let a = try makeSession("a", frames: 3, t0: t0)
        let b = try makeSession("b", frames: 3, t0: t0 + 20)        // b's first frame at a's last frame's time
        let lines = try String(contentsOf: a.url.appendingPathComponent("frames.jsonl"), encoding: .utf8).split(separator: "\n")
        try writeLog(a, [String(lines[0]), String(lines[2])])       // frame 2 lost its line
        let m = try Merge.merge([b, a], root: root).session
        XCTAssertEqual(bytes(m.frames()), bytes(a.frames() + b.frames()))
        let recs = log(m)
        XCTAssertNil(recs[1]["t"])
        XCTAssertEqual(recs[1]["i"] as? Int, 2)
        let parts = diskMeta(m)["parts"] as! [[String: Any]]
        XCTAssertEqual(parts.count, 1)
        XCTAssertEqual(parts[0]["resumed"] as? Double, t0 + 20)
        XCTAssertEqual(parts[0]["from_frame"] as? Int, 4)
    }

    func testSessionsWithoutALogUseFileTimes() throws {
        let a = try makeSession("a", frames: 2, t0: t0, log: false)
        let b = try makeSession("b", frames: 2, t0: t0 + 600, log: false)
        let fm = FileManager.default
        for (k, f) in (a.frames() + b.frames()).enumerated() {
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: t0 + Double(k) * 10)], ofItemAtPath: f.path)
        }
        let m = try Merge.merge([b, a], root: root).session
        XCTAssertEqual(bytes(m.frames()), bytes(a.frames() + b.frames()))
        XCTAssertEqual(times(m), [t0, t0 + 10, t0 + 20, t0 + 30])
    }

    func testEditsTranslateIntoTheNewNumbering() throws {
        let a = try makeSession("a", frames: 10, t0: t0, meta: ["edit": ["start": 3, "end": 8, "cuts": [[5, 5]]]])
        let b = try makeSession("b", frames: 6, t0: t0 + 1000, meta: ["edit": ["start": 2, "end": 5, "cuts": [[3, 3]]]])
        let c = try makeSession("c", frames: 8, t0: t0 + 2000, meta: ["edit": ["start": 2, "end": 6, "cuts": [[4, 4]]]])
        let m = try Merge.merge([a, b, c], root: root).session
        // a: 1-10, b: 11-16, c: 17-24
        let e = FrameEdit.normalise(diskMeta(m)["edit"])
        XCTAssertEqual(e.start, 3)
        XCTAssertEqual(e.end, 22)
        XCTAssertEqual(e.cuts, [5...5, 9...11, 13...13, 16...17, 20...20])
        let kept = [a, b, c].flatMap { $0.keptFrames() }
        XCTAssertEqual(bytes(Session.open(m.url).keptFrames()), bytes(kept))
    }

    func testEditsWithGapsInNumberingAndWholePartsRemoved() throws {
        let a0 = try makeSession("a", frames: 6, t0: t0, meta: ["edit": ["start": 99]])         // trims every frame away
        try FileManager.default.removeItem(at: a0.frames()[2])                                   // a's numbers: 1 2 4 5 6
        let a = Session.open(a0.url)
        let b = try makeSession("b", frames: 4, t0: t0 + 1000, meta: ["edit": ["cuts": [[2, 3]]]])
        let c = try makeSession("c", frames: 3, t0: t0 + 2000, meta: ["edit": ["end": 0]])      // junk end: normalised away
        let m = try Merge.merge([a, b, c], root: root).session
        let kept = [a, b, c].flatMap { $0.keptFrames() }
        XCTAssertEqual(numbers(kept), [1, 4, 1, 2, 3])
        XCTAssertEqual(bytes(Session.open(m.url).keptFrames()), bytes(kept))
        let raw = diskMeta(m)["edit"]
        XCTAssertEqual(FrameEdit.normalise(raw).json as NSDictionary, raw as? NSDictionary, "written already clean")
    }

    func testSourcePartsAreCarriedOverRenumbered() throws {
        // a: frames 1 2 3 4, carried on at 3. b: frames 1 2 5 6 7 (a gap), carried on at 5, plus junk
        // entries and one at its first frame, which is no join at all.
        let a = try makeSession("a", frames: 4, t0: t0, meta: ["parts": [["resumed": t0 + 15, "from_frame": 3]]])
        let b = try makeSession("b", frames: 2, t0: t0 + 3600,
                                meta: ["parts": [["resumed": t0 + 4000, "from_frame": 5], ["from_frame": "x"], "junk",
                                                 ["resumed": t0 + 3999, "from_frame": 1]]])
        try addFrames(b, first: 5, count: 3, t0: t0 + 4000)
        let m = try Merge.merge([b, a], root: root).session
        let parts = diskMeta(m)["parts"] as! [[String: Any]]
        XCTAssertEqual(parts.map { $0["from_frame"] as? Int }, [3, 5, 7], "a's 3, b's start, b's 5 (its 3rd frame)")
        XCTAssertEqual(parts.map { $0["resumed"] as? Double }, [t0 + 15, t0 + 3600, t0 + 4000])
        XCTAssertEqual(Session.open(m.url).partStarts(), [3, 5, 7])
    }

    func testCancelAndCopyFailureLeaveNothing() throws {
        let (a, b) = try two()
        let before = snapshot(root)
        var cancel = false
        Merge.freeSpaceOverride = { _ in Int64.max }
        let cancelled = failure { _ = try Merge.merge([a, b], root: root, progress: { d, _ in if d >= 3 { cancel = true } },
                                                      isCancelled: { cancel }) }
        guard case .cancelled = cancelled else { return XCTFail("\(String(describing: cancelled))") }
        XCTAssertEqual(snapshot(root), before)

        var count = 0
        Merge.copyFile = { s, d in
            count += 1
            if count == 6 { throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "Disk went away."]) }
            try FileManager.default.copyItem(at: s, to: d)
        }
        guard case .failed(let why) = failure({ _ = try Merge.merge([a, b], root: root) }) else { return XCTFail() }
        XCTAssertTrue(why.contains("Disk went away."), why)
        XCTAssertEqual(snapshot(root), before)

        // A copy that comes out a byte short is caught before it becomes a session.
        Merge.copyFile = { s, d in
            try FileManager.default.copyItem(at: s, to: d)
            if d.lastPathComponent == "frame_000007.jpg" {
                let h = try FileHandle(forWritingTo: d)
                try h.truncate(atOffset: try h.seekToEnd() - 1)
                try h.close()
            }
        }
        guard case .failed(let short) = failure({ _ = try Merge.merge([a, b], root: root) }) else { return XCTFail() }
        XCTAssertTrue(short.contains("frame_000007"), short)
        XCTAssertEqual(snapshot(root), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), ["a", "b"])
    }

    func testNotEnoughSpace() throws {
        let (a, b) = try two()
        let before = snapshot(root)
        Merge.freeSpaceOverride = { _ in 1000 }
        let e = failure { _ = try Merge.merge([a, b], root: root) }
        guard case let .notEnoughSpace(need, free) = e else { return XCTFail("\(String(describing: e))") }
        XCTAssertEqual(free, 1000)
        XCTAssertGreaterThan(need, Merge.spaceMargin)
        XCTAssertTrue(e?.errorDescription?.hasPrefix("There isn't enough free space.") == true)
        XCTAssertEqual(snapshot(root), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), ["a", "b"])
        let p = try Merge.plan([a, b], root: root)
        XCTAssertFalse(p.enoughSpace)
        XCTAssertEqual(p.free, 1000)
        XCTAssertTrue(p.warnings.contains { $0.contains("enough free space") })
    }

    func testScanSkipsDotFoldersAndCleanupStaleOnlyRemovesOldMergingFolders() throws {
        let (a, b) = try two()
        let fm = FileManager.default
        let half = root.appendingPathComponent(".merging-abc", isDirectory: true)
        try fm.createDirectory(at: half.appendingPathComponent("frames"), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: half.appendingPathComponent("session.json"))
        try Data("x".utf8).write(to: half.appendingPathComponent("frames/frame_000001.jpg"))
        XCTAssertEqual(Set(names(SessionStore.scan(root))), ["a", "b"])
        XCTAssertEqual(Merge.cleanupStale(root: root), 0, "fresh: could be a merge in progress")

        let old = Date(timeIntervalSince1970: 1_000_000_000)
        for p in ["frames", "session.json", ""] {
            try fm.setAttributes([.modificationDate: old], ofItemAtPath: half.appendingPathComponent(p).path)
        }
        let other = root.appendingPathComponent(".other", isDirectory: true)
        try fm.createDirectory(at: other, withIntermediateDirectories: false)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: other.path)
        // A link named like a merge folder is never followed, however old its target.
        let target = root.appendingPathComponent("target", isDirectory: true)
        try fm.createDirectory(at: target, withIntermediateDirectories: false)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: target.path)
        try fm.createSymbolicLink(at: root.appendingPathComponent(".merging-link"), withDestinationURL: target)
        // A plain file with the prefix isn't a folder this made.
        try Data().write(to: root.appendingPathComponent(".merging-file"))
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: root.appendingPathComponent(".merging-file").path)

        XCTAssertEqual(Merge.cleanupStale(root: root), 1)
        XCTAssertFalse(fm.fileExists(atPath: half.path))
        for keep in [other, target, a.url, b.url, root.appendingPathComponent(".merging-file")] {
            XCTAssertTrue(fm.fileExists(atPath: keep.path), keep.lastPathComponent)
        }
        XCTAssertNotNil(try? fm.destinationOfSymbolicLink(atPath: root.appendingPathComponent(".merging-link").path))

        // olderThan and now decide what counts as old.
        let fresh = root.appendingPathComponent(".merging-new", isDirectory: true)
        try fm.createDirectory(at: fresh, withIntermediateDirectories: false)
        XCTAssertEqual(Merge.cleanupStale(root: root, olderThan: 3600, now: Date().addingTimeInterval(1800)), 0)
        XCTAssertEqual(Merge.cleanupStale(root: root, olderThan: 3600, now: Date().addingTimeInterval(7200)), 1)
        XCTAssertEqual(Merge.cleanupStale(root: root.appendingPathComponent("missing")), 0, "never throws")
    }

    func testStillSafeToRemove() throws {
        let (a, b) = try two()
        let other = try makeSession("other", frames: 2, t0: t0 + 9000)
        let m = try Merge.merge([a, b], root: root).session
        var r = Merge.stillSafeToRemove(merged: m, sessions: [a, b])
        XCTAssertEqual(r.ok, [a, b])
        XCTAssertTrue(r.keep.isEmpty)
        r = Merge.stillSafeToRemove(merged: m, sessions: [a, b], isLive: { $0.url.lastPathComponent == "a" })
        XCTAssertEqual(r.ok, [b])
        XCTAssertEqual(r.keep.first?.1, "it's recording right now")
        try FileManager.default.copyItem(at: b.frames()[0], to: b.framesDir.appendingPathComponent("frame_000099.jpg"))
        r = Merge.stillSafeToRemove(merged: m, sessions: [a, b, other])
        XCTAssertEqual(r.ok, [a])
        XCTAssertEqual(r.keep.map(\.1), ["it has new frames since the merge", "it wasn't part of the merge"])
    }

    func testRemoveOriginalsReportsAFolderThatIsGone() throws {
        // Only the missing-folder path: the real Trash isn't something to exercise in a test.
        let a = try makeSession("a", frames: 2, t0: t0)
        try FileManager.default.removeItem(at: a.url)
        let r = Merge.removeOriginals([a])
        XCTAssertTrue(r.removed.isEmpty)
        XCTAssertEqual(r.notRemoved.count, 1)
        XCTAssertEqual(r.notRemoved.first?.0, a)
        XCTAssertEqual(r.notRemoved.first?.1, "it isn't there any more")
    }
}
