import Foundation
import CoreGraphics

enum MergeError: LocalizedError {
    case tooFew, notEnoughSpace(need: Int64, free: Int64), cancelled, failed(String)

    var errorDescription: String? {
        switch self {
        case .tooFew: return "Pick at least two sessions that have frames to merge."
        case let .notEnoughSpace(need, free):
            return "There isn't enough free space. This merge needs \(Fmt.bytes(need)) and there's \(Fmt.bytes(free))."
        case .cancelled: return "The merge was cancelled."
        case .failed(let why): return why
        }
    }
}

/// Join sessions that got split in two into one new session. Port of rewnd/merge.py.
///
/// Merging COPIES: frames go into a new session ordered by capture time and renumbered from 1, with
/// a fresh frames.jsonl that keeps every frame's original time and exposure value. The sources are
/// only ever read. The copy is built in a ".merging-…" folder (the library skips dot folders) and
/// renamed to its real name only once every frame is copied and checked, so a merge that fails, is
/// cancelled or is cut short by a crash never shows up as a half-finished session.
enum Merge {
    static let tmpPrefix = ".merging-"
    static let gapWarn = 60.0                           // seconds between sessions before the jump is worth a word
    static let spaceMargin: Int64 = 64 * 1024 * 1024    // kept spare on top of what the copy needs (plus 1%)
    private static let droppedKeys = ["title", "started", "ended", "edit", "parts", "merged_from"]

    // Test hooks. Nothing in the app sets them.
    static var freeSpaceOverride: ((URL) -> Int64?)?
    static var copyFile: (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) }

    struct Row {
        let session: Session
        let name: String
        let title: String
        let frames: Int
        let first: Double?
        let last: Double?
        let size: Int64
        let frameBytes: Int64
        let interval: Double?
        let frameSize: CGSize?
        let videos: Int
        let hasEdit: Bool
    }

    struct Plan {
        let rows: [Row]                // sessions with frames, in merge order
        let skipped: [Session]         // sessions with none
        let frames: Int
        let frameBytes: Int64
        let bytesNeeded: Int64         // with the margin
        let free: Int64?               // nil when the destination can't be checked
        let enoughSpace: Bool
        let videos: Int                // exported videos in the sources, which aren't copied
        let edits: Int                 // sessions with a trim or cuts
        let interleaved: Bool
        let warnings: [String]
        let first: Double?
        let last: Double?
    }

    // MARK: reading the sources

    /// A number from JSON, or nil. Booleans are numbers to JSONSerialization but never times.
    private static func number(_ v: Any?) -> NSNumber? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), double(n).isFinite else { return nil }
        return n
    }

    /// JSONSerialization hands back NSDecimalNumber for long numbers, and its doubleValue can be off
    /// in the last digit; reading its text is exact.
    private static func double(_ n: NSNumber) -> Double {
        n is NSDecimalNumber ? Double(n.stringValue) ?? n.doubleValue : n.doubleValue
    }

    /// The number as JSON text that reads back as the same value, so a time is copied, not reformatted.
    static func jsonNumber(_ n: NSNumber) -> String {
        if n is NSDecimalNumber { return n.stringValue }
        switch String(cString: n.objCType) {
        case "d", "f": return "\(n.doubleValue)"   // Swift prints the shortest text that round-trips
        default: return n.stringValue
        }
    }

    private static func fileSize(_ url: URL) -> Int64? {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value
    }

    private static func mtime(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// {frame number: (t, ev)} straight from frames.jsonl, values untouched. Bad lines are skipped,
    /// like Session.timestamps does; a later line for the same frame wins.
    private static func readLog(_ url: URL) -> [Int: (t: NSNumber?, ev: NSNumber?)] {
        var out: [Int: (t: NSNumber?, ev: NSNumber?)] = [:]
        guard let data = try? Data(contentsOf: url.appendingPathComponent("frames.jsonl")) else { return out }
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let i = number(obj["i"]).map(double), abs(i) < 9e15 else { continue }
            out[Int(i)] = (number(obj["t"]), number(obj["ev"]))
        }
        return out
    }

    /// One session as the merge sees it: a snapshot of its frames, their times and sizes.
    private struct Source {
        let session: Session
        let meta: [String: Any]
        let frames: [URL]
        let numbers: [Int]
        let t: [NSNumber?]
        let ev: [NSNumber?]
        let bytes: [Int64]     // -1 when it couldn't be read, so the check after copying fails
        let first: Double?
        let last: Double?
        let started: Double
        let key: [Double]

        var name: String { session.url.lastPathComponent }
        var edit: FrameEdit { FrameEdit.normalise(meta["edit"]) }
        var frameBytes: Int64 { bytes.reduce(0) { $0 + max(0, $1) } }
        var sortFirst: Double { key.first ?? started }
        var title: String {
            if let t = meta["title"] as? String, !t.isEmpty { return t }
            return Fmt.sessionTitle.string(from: Date(timeIntervalSince1970: started))
        }

        init(_ s: Session) {
            session = s
            // From disk, not the object's copy: another screen may have saved a trim or a name since.
            meta = Session.readMeta(s.url)
            frames = s.frames()
            numbers = frames.map { Session.frameIndex($0.lastPathComponent) ?? 0 }
            var log = Merge.readLog(s.url)
            if log.isEmpty {   // old sessions without a log: file times, as Session.timestamps does
                for (f, n) in zip(frames, numbers) {
                    if let d = Merge.mtime(f) {
                        log[n] = (NSNumber(value: (d.timeIntervalSince1970 * 1000).rounded() / 1000), nil)
                    }
                }
            }
            t = numbers.map { log[$0]?.t }
            ev = numbers.map { log[$0]?.ev }
            bytes = frames.map { Merge.fileSize($0) ?? -1 }
            let known = t.compactMap { $0.map(Merge.double) }
            first = known.first
            last = known.last
            if let n = Merge.number(meta["started"]), Merge.double(n) != 0 {
                started = Merge.double(n)
            } else if let f = frames.first, let d = Merge.mtime(f) {
                started = d.timeIntervalSince1970
            } else {
                started = s.started
            }
            // The time each frame is sorted by: its own, or the one before it when missing, and never
            // earlier than the frame before it (a clock that stepped back). So a session's frames always
            // stay in their own order, and only the order between sessions comes from the clock.
            var keys: [Double?] = []
            var run: Double?
            for v in t {
                if let v { run = max(run ?? -.infinity, Merge.double(v)) }
                keys.append(run)
            }
            let fill = first ?? started
            key = keys.map { $0 ?? fill }
        }
    }

    /// Distinct sessions: those with frames ordered by start time, and those without any.
    private static func sources(_ sessions: [Session]) -> (full: [Source], empty: [Source]) {
        var seen = Set<String>(), out: [Source] = []
        for s in sessions where seen.insert(s.url.standardizedFileURL.resolvingSymlinksInPath().path).inserted {
            out.append(Source(s))
        }
        let full = out.filter { !$0.frames.isEmpty }
            .sorted { ($0.sortFirst, $0.started, $0.name) < ($1.sortFirst, $1.started, $1.name) }
        return (full, out.filter { $0.frames.isEmpty })
    }

    /// (source index, position) for every frame, by capture time. Ties keep session order, then frame
    /// order. Also whether the sessions' frames interleave.
    private static func order(_ sources: [Source]) -> (order: [(Int, Int)], interleaved: Bool) {
        var all: [(Double, Int, Int)] = []
        for (si, src) in sources.enumerated() {
            for (pos, k) in src.key.enumerated() { all.append((k, si, pos)) }
        }
        all.sort { $0 < $1 }
        let order = all.map { ($0.1, $0.2) }
        return (order, zip(order, order.dropFirst()).contains { $0.0 > $1.0 })
    }

    static func freeSpace(_ root: URL) -> Int64? {
        if let o = freeSpaceOverride { return o(root) }
        var url = root.standardizedFileURL
        while !FileManager.default.fileExists(atPath: url.path), url.path != "/" { url = url.deletingLastPathComponent() }
        return Platform.freeSpace(at: url)
    }

    /// What a merge writes (the frames, the log and session.json), plus the margin kept spare.
    static func bytesNeeded(frameBytes: Int64, frames: Int) -> Int64 {
        let data = frameBytes + Int64(frames) * 48 + 64 * 1024
        return data + spaceMargin + data / 100
    }

    private static func every(_ d: Double) -> String {
        "every \(d == d.rounded() && abs(d) < 1e15 ? String(Int(d)) : String(d))s"
    }

    // MARK: the plan the review screen shows

    /// What merging these sessions would do. Reads only.
    static func plan(_ sessions: [Session], root: URL?) throws -> Plan {
        let (full, empty) = sources(sessions)
        guard full.count >= 2 else { throw MergeError.tooFew }
        let interleaved = order(full).interleaved
        let rows = full.map { src -> Row in
            let size = src.session.sizeBytes()
            return Row(session: src.session, name: src.name, title: src.title, frames: src.frames.count,
                       first: src.first, last: src.last, size: size > 0 ? size : src.frameBytes,
                       frameBytes: src.frameBytes,
                       interval: number(src.meta["interval"]).map(double).flatMap { $0 > 0 ? $0 : nil },
                       frameSize: imageSize(src.frames[0]), videos: src.session.videos().count,
                       hasEdit: !src.edit.isEmpty)
        }
        let frames = rows.reduce(0) { $0 + $1.frames }
        let fbytes = rows.reduce(Int64(0)) { $0 + $1.frameBytes }
        let need = bytesNeeded(frameBytes: fbytes, frames: frames)
        let free = root.flatMap(freeSpace)

        var warnings: [String] = []
        var sizes: [CGSize] = []
        for r in rows { if let s = r.frameSize, !sizes.contains(s) { sizes.append(s) } }
        if sizes.count > 1 {
            let list = sizes.map { "\(Int($0.width))×\(Int($0.height))" }.joined(separator: ", ")
            warnings.append("The sessions have different frame sizes (\(list)). The video will scale them to match.")
        }
        var intervals: [Double] = []
        for r in rows { if let i = r.interval, !intervals.contains(i) { intervals.append(i) } }
        if intervals.count > 1 {
            warnings.append("The sessions were shot at different intervals (\(intervals.map(every).joined(separator: ", "))), "
                            + "so the parts will play at different speeds.")
        }
        if interleaved {
            warnings.append("Some sessions overlap in time, so their frames will be interleaved by capture time."
                            + (rows.contains { $0.hasEdit } ? " Their trims and cuts can't be carried over." : ""))
        } else {
            for (a, b) in zip(full, full.dropFirst()) {
                if let l = a.last, let f = b.first, f - l > gapWarn {
                    let gap = Fmt.short(f - l)
                    warnings.append("There's \(gap) between “\(a.title)” and “\(b.title)”. The stopwatch will jump forward by \(gap).")
                }
            }
        }
        for src in empty { warnings.append("“\(src.title)” has no frames, so it's skipped.") }
        if let free, free < need {
            warnings.append("There isn't enough free space. This needs \(Fmt.bytes(need)) and there's \(Fmt.bytes(free)).")
        }

        return Plan(rows: rows, skipped: empty.map(\.session), frames: frames, frameBytes: fbytes, bytesNeeded: need,
                    free: free, enoughSpace: free.map { $0 >= need } ?? true,
                    videos: rows.reduce(0) { $0 + $1.videos }, edits: rows.filter(\.hasEdit).count,
                    interleaved: interleaved, warnings: warnings,
                    first: rows.lazy.compactMap(\.first).first, last: rows.compactMap(\.last).max())
    }

    // MARK: carrying trims and cuts over

    /// The sources' edits as one edit in the merged numbering, for sources that follow one another.
    ///
    /// Each source's removed frames are worked out with its own edit, then written as ranges of new
    /// numbers: the first source's trimmed head stays a start and the last source's trimmed tail stays
    /// an end (so the merged session's trim handles work as before); everything else is a cut. Works
    /// on positions, not numbers, so gaps in a source's numbering can't shift anything.
    private static func translateEdits(_ sources: [Source], offsets: [Int]) -> FrameEdit {
        var out = FrameEdit()
        var removed: [Int] = []   // new numbers, in order
        let lastSource = sources.count - 1
        for (si, (src, off)) in zip(sources, offsets).enumerated() {
            let e = src.edit
            if e.isEmpty { continue }
            let keep = e.keeper()
            let nums = src.numbers, n = nums.count
            var head = 0, tail = 0
            if let lo = e.start { while head < n, nums[head] < lo { head += 1 } }
            if let hi = e.end { while tail < n - head, nums[n - 1 - tail] > hi { tail += 1 } }
            for (pos, num) in nums.enumerated() where !keep(num) {
                if si == 0, pos < head, head < n { continue }                   // becomes the start, below
                if si == lastSource, pos >= n - tail, tail < n { continue }     // becomes the end, below
                removed.append(off + pos + 1)
            }
            if si == 0, head > 0, head < n { out.start = off + head + 1 }
            if si == lastSource, tail > 0, tail < n { out.end = off + n - tail }
        }
        var cuts: [ClosedRange<Int>] = []
        for num in removed {
            if let c = cuts.last, num == c.upperBound + 1 { cuts[cuts.count - 1] = c.lowerBound...num }
            else { cuts.append(num...num) }
        }
        out.cuts = cuts
        return out.normalised
    }

    // MARK: the merge

    private static func finalURL(_ root: URL, started: Double) -> URL {
        let stem = Fmt.folderName.string(from: Date(timeIntervalSince1970: started)) + "_merged"
        var url = root.appendingPathComponent(stem, isDirectory: true), n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = root.appendingPathComponent("\(stem)_\(n)", isDirectory: true)
            n += 1
        }
        return url
    }

    /// A time for session.json that is written as 1797116185.751, not 1797116185.7509999.
    private static func tidy(_ t: Double) -> NSNumber { NSDecimalNumber(string: "\(t)") }

    private static func meta(_ sources: [Source], interleaved: Bool, offsets: [Int], title: String?) -> [String: Any] {
        let first = sources[0]
        var meta = first.meta
        for k in droppedKeys { meta.removeValue(forKey: k) }
        if meta["app"] == nil { meta["app"] = "rewnd" }
        if meta["version"] == nil { meta["version"] = 1 }
        let starts = sources.map(\.started).filter { $0 != 0 } + sources.compactMap(\.first)
        meta["started"] = starts.min() ?? Date().timeIntervalSince1970
        let ends = sources.compactMap { number($0.meta["ended"]).map(double) } + sources.compactMap(\.last)
        meta["ended"] = ends.max() ?? NSNull()
        // The name typed in the dialog, else the first session's own name, else none (the date shows).
        let typed = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let own = ((first.meta["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        meta["title"] = typed.isEmpty ? own : typed
        meta["merged_from"] = sources.map { src -> [String: Any] in
            var entry: [String: Any] = ["name": src.name, "frames": src.frames.count, "started": src.started]
            if !src.edit.isEmpty { entry["edit"] = src.edit.json }   // for the record, in that session's numbering
            return entry
        }
        if !interleaved {
            var parts: [(from: Int, resumed: Any)] = []
            for (si, (src, off)) in zip(sources, offsets).enumerated() {
                if si > 0 { parts.append((off + 1, tidy(src.first ?? src.key[0]))) }
                // a source that was itself resumed (or merged) keeps its own joins, renumbered
                for p in (src.meta["parts"] as? [Any]) ?? [] {
                    guard let p = p as? [String: Any] else { continue }
                    let raw = p["from_frame"]
                    guard let num = FrameEdit.whole(raw) ?? (raw as? String).flatMap({ Int($0) }) else { continue }
                    if let pos = src.numbers.firstIndex(where: { $0 >= num }), pos > 0 {
                        parts.append((off + pos + 1, number(p["resumed"]).map { tidy(double($0)) } ?? NSNull()))
                    }
                }
            }
            if !parts.isEmpty {
                meta["parts"] = parts.enumerated()
                    .sorted { ($0.element.from, $0.offset) < ($1.element.from, $1.offset) }
                    .map { ["resumed": $0.element.resumed, "from_frame": $0.element.from] as [String: Any] }
            }
        }
        return meta
    }

    /// Copy these sessions into one new session in root and return it, with notes worth showing
    /// (dropped edits, say). Whatever happens, the sources are only read, and the only folder ever
    /// removed is the .merging- folder this call made. Run it off the main actor.
    static func merge(_ sessions: [Session], root: URL, title: String? = nil,
                      progress: ((Int, Int) -> Void)? = nil, isCancelled: (() -> Bool)? = nil) throws -> (session: Session, notes: [String]) {
        let fm = FileManager.default
        let sources = Self.sources(sessions).full
        guard sources.count >= 2 else { throw MergeError.tooFew }
        let (order, interleaved) = Self.order(sources)
        let total = order.count
        let need = bytesNeeded(frameBytes: sources.reduce(0) { $0 + $1.frameBytes }, frames: total)
        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
        } catch {
            throw MergeError.failed("Couldn't open the sessions folder. \(error.localizedDescription)")
        }
        // When the volume won't say, go ahead: the checks after copying catch a copy that ran short.
        if let free = freeSpace(root), free < need { throw MergeError.notEnoughSpace(need: need, free: free) }

        var offsets: [Int] = [], acc = 0
        for src in sources { offsets.append(acc); acc += src.frames.count }
        var notes: [String] = []
        let edit: FrameEdit
        if interleaved {
            edit = FrameEdit()
            if sources.contains(where: { !$0.edit.isEmpty }) {
                notes.append("The sessions overlap in time, so their trims and cuts weren't carried over.")
            }
        } else {
            edit = translateEdits(sources, offsets: offsets)
        }
        var meta = Self.meta(sources, interleaved: interleaved, offsets: offsets, title: title)
        if !edit.isEmpty { meta["edit"] = edit.json }

        // Created here, never reused: a folder that already exists is someone else's.
        var tmp = root
        for attempt in 0... {
            tmp = root.appendingPathComponent(tmpPrefix + UUID().uuidString.prefix(8).lowercased(), isDirectory: true)
            do {
                try fm.createDirectory(at: tmp, withIntermediateDirectories: false)
                break
            } catch {
                if attempt >= 5 { throw MergeError.failed("Couldn't make a folder for the merge. \(error.localizedDescription)") }
            }
        }
        func checkCancel() throws { if isCancelled?() == true { throw MergeError.cancelled } }

        do {
            let framesDir = tmp.appendingPathComponent("frames", isDirectory: true)
            try fm.createDirectory(at: framesDir, withIntermediateDirectories: false)
            let step = max(1, total / 200)
            var lines: [String] = [], expected: [(dst: URL, src: URL, size: Int64)] = []
            lines.reserveCapacity(total)
            for (k, (si, pos)) in order.enumerated() {
                try checkCancel()
                let new = k + 1, src = sources[si]
                let dst = framesDir.appendingPathComponent(Session.frameName(new))
                do {
                    try copyFile(src.frames[pos], dst)
                } catch {
                    throw MergeError.failed("Couldn't copy \(src.frames[pos].lastPathComponent) from “\(src.title)”. \(error.localizedDescription)")
                }
                expected.append((dst, src.frames[pos], src.bytes[pos]))
                var line = "{\"i\": \(new)"
                if let t = src.t[pos] { line += ", \"t\": \(jsonNumber(t))" }
                if let ev = src.ev[pos] { line += ", \"ev\": \(jsonNumber(ev))" }
                lines.append(line + "}")
                if new % step == 0 || new == total { progress?(new, total) }
            }
            try checkCancel()
            let logURL = tmp.appendingPathComponent("frames.jsonl"), metaURL = tmp.appendingPathComponent("session.json")
            try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: logURL)
            try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys]).write(to: metaURL)

            // Check everything before it becomes a session.
            let onDisk = try fm.contentsOfDirectory(atPath: framesDir.path).count
            if onDisk != total { throw MergeError.failed("The copy has \(onDisk) frames instead of \(total).") }
            for e in expected {
                let got = fileSize(e.dst)
                if got == nil || got != e.size || got != fileSize(e.src) {
                    throw MergeError.failed("\(e.dst.lastPathComponent) didn't copy completely.")
                }
            }
            let written = String(decoding: try Data(contentsOf: logURL), as: UTF8.self)
                .split(whereSeparator: \.isNewline).filter { !$0.allSatisfy(\.isWhitespace) }.count
            if written != total { throw MergeError.failed("The frame log didn't write completely.") }
            if Session.readMeta(tmp)["merged_from"] == nil { throw MergeError.failed("session.json didn't write completely.") }
            try checkCancel()

            let final = finalURL(root, started: (meta["started"] as? Double) ?? Date().timeIntervalSince1970)
            try fm.moveItem(at: tmp, to: final)   // same folder, so a rename; refuses to replace anything
            return (Session.open(final), notes)
        } catch {
            try? fm.removeItem(at: tmp)
            if error is MergeError { throw error }
            throw MergeError.failed("The merge couldn't finish. \(error.localizedDescription)")
        }
    }

    /// Remove .merging- folders left behind by a merge that crashed, once they're old enough that no
    /// merge can still be writing to them. They only ever hold copies. Returns how many went.
    @discardableResult
    static func cleanupStale(root: URL, olderThan: Double = 24 * 3600, now: Date = Date()) -> Int {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: root.path) else { return 0 }
        var gone = 0
        for name in names where name.hasPrefix(tmpPrefix) {
            let d = root.appendingPathComponent(name, isDirectory: true)
            // attributesOfItem doesn't follow symlinks, so a link named .merging- is never followed.
            guard let attrs = try? fm.attributesOfItem(atPath: d.path), attrs[.type] as? FileAttributeType == .typeDirectory,
                  var newest = attrs[.modificationDate] as? Date,
                  let children = try? fm.contentsOfDirectory(atPath: d.path) else { continue }
            for c in children {
                if let m = (try? fm.attributesOfItem(atPath: d.appendingPathComponent(c).path))?[.modificationDate] as? Date {
                    newest = max(newest, m)
                }
            }
            if now.timeIntervalSince(newest) > olderThan, (try? fm.removeItem(at: d)) != nil { gone += 1 }
        }
        return gone
    }

    // MARK: the originals, afterwards

    /// Which originals can go now. A source that is recording again, or has gained frames since the
    /// merge, holds frames the merged session doesn't, so it stays. Reasons are lowercase fragments.
    static func stillSafeToRemove(merged: Session, sessions: [Session],
                                  isLive: ((Session) -> Bool)? = nil) -> (ok: [Session], keep: [(Session, String)]) {
        var disk = Session.readMeta(merged.url)
        if disk.isEmpty { disk["merged_from"] = merged.meta("merged_from") }
        var counts: [String: Int?] = [:]
        for case let e as [String: Any] in (disk["merged_from"] as? [Any]) ?? [] {
            if let name = e["name"] as? String { counts[name] = FrameEdit.whole(e["frames"]) }
        }
        var ok: [Session] = [], keep: [(Session, String)] = []
        for s in sessions {
            guard let count = counts[s.url.lastPathComponent] else { keep.append((s, "it wasn't part of the merge")); continue }
            if isLive?(s) == true { keep.append((s, "it's recording right now")) }
            else if s.frames().count != count { keep.append((s, "it has new frames since the merge")) }
            else { ok.append(s) }
        }
        return (ok, keep)
    }

    /// macOS: move each folder to the Trash, where it can be put back; one the Trash won't take is
    /// left exactly where it is. iOS gives apps no Trash, so there it is a permanent delete, and the
    /// screen asking must say so. Reasons are lowercase fragments.
    static func removeOriginals(_ sessions: [Session]) -> (removed: [Session], notRemoved: [(Session, String)]) {
        let fm = FileManager.default
        var removed: [Session] = [], notRemoved: [(Session, String)] = []
        for s in sessions {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: s.url.path, isDirectory: &isDir), isDir.boolValue else {
                notRemoved.append((s, "it isn't there any more"))
                continue
            }
            do {
                #if os(macOS)
                try s.trash()
                #else
                try s.delete()
                #endif
                if fm.fileExists(atPath: s.url.path) {
                    notRemoved.append((s, Session.canTrash ? "the Trash wouldn't take it" : "it couldn't be deleted"))
                } else {
                    removed.append(s)
                }
            } catch {
                notRemoved.append((s, error.localizedDescription))
            }
        }
        return (removed, notRemoved)
    }
}
