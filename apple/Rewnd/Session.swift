import Foundation

/// One recording: a folder with frames/frame_000001.jpg…, a frames.jsonl log of capture times
/// and session.json. Identical layout to the desktop app (rewnd/session.py), so a session folder
/// copied between a Mac and a PC opens and re-exports in either.
final class Session: Identifiable, Hashable, @unchecked Sendable {
    let url: URL
    private let lock = NSLock()
    private var _meta: [String: Any]

    /// The folder's real path. Two URLs for one folder can differ (a trailing slash, /var against
    /// /private/var), and the library has to know its copy of the session being recorded from the
    /// recorder's, or it would offer to delete or merge it.
    private let key: String

    var id: URL { url }

    init(url: URL, meta: [String: Any]) {
        self.url = url
        self.key = url.resolvingSymlinksInPath().standardizedFileURL.path
        self._meta = meta
    }

    static func == (a: Session, b: Session) -> Bool { a.key == b.key }
    func hash(into h: inout Hasher) { h.combine(key) }

    // MARK: creation

    static func create(root: URL, prefs: Prefs, camera: String?, resolution: String?) throws -> Session {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let name = Fmt.folderName.string(from: Date())
        var url = root.appendingPathComponent(name, isDirectory: true)
        var n = 2
        while fm.fileExists(atPath: url.path) {
            url = root.appendingPathComponent("\(name)_\(n)", isDirectory: true)
            n += 1
        }
        try fm.createDirectory(at: url.appendingPathComponent("frames", isDirectory: true),
                               withIntermediateDirectories: true)
        var meta: [String: Any] = [
            "app": "rewnd",
            "version": 1,
            "platform": Platform.isMac ? "macos" : "ios",
            "title": "",
            "started": Date().timeIntervalSince1970,
            "ended": NSNull(),
            "interval": prefs.interval,
            "camera": camera ?? NSNull(),
            "resolution": resolution ?? NSNull(),
        ]
        meta["look"] = JSON.object(prefs.look)
        meta["overlay"] = JSON.object(prefs.overlay)
        meta["export"] = JSON.object(prefs.export)
        let s = Session(url: url, meta: meta)
        try s.saveMeta()
        return s
    }

    static func open(_ url: URL) -> Session {
        var meta: [String: Any] = [:]
        if let data = try? Data(contentsOf: url.appendingPathComponent("session.json")),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            meta = obj
        }
        return Session(url: url, meta: meta)
    }

    /// session.json as a dictionary; empty when it is missing or unreadable.
    static func readMeta(_ url: URL) -> [String: Any] {
        guard let data = try? Data(contentsOf: url.appendingPathComponent("session.json")),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return obj
    }

    private static func write(_ meta: [String: Any], to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url.appendingPathComponent("session.json"), options: .atomic)
    }

    /// Writes this object's whole copy. Only for a session this object has just created: anywhere
    /// else it could put back old values over what another screen saved. Use `updateMeta`.
    private func saveMeta() throws {
        try Self.write(withMeta { $0 }, to: url)
    }

    /// Set only these keys, on top of session.json as it is on disk now (nil writes null). Port of
    /// the desktop update_meta. The recorder holds one Session for a folder while the library and
    /// export screens hold others, so a whole-object save from any of them would undo the rest.
    func updateMeta(_ keys: [String: Any?]) throws {
        // One read-change-write at a time across every Session object: the exporter saves from a
        // background task while a screen may be saving a name or a trim for the same folder.
        Self.writeLock.lock(); defer { Self.writeLock.unlock() }
        let clean = keys.mapValues { $0 ?? NSNull() }
        var merged = Self.readMeta(url)
        if merged.isEmpty { merged = withMeta { $0 } }
        merged.merge(clean) { _, new in new }
        try Self.write(merged, to: url)
        withMeta { $0.merge(merged) { _, new in new } }
    }

    private static let writeLock = NSLock()

    /// Pick up what other Session objects for this folder have saved since this one was read.
    func refresh() {
        let disk = Self.readMeta(url)
        if !disk.isEmpty { withMeta { $0 = disk } }
    }

    private func withMeta<T>(_ body: (inout [String: Any]) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body(&_meta)
    }

    func meta(_ key: String) -> Any? { withMeta { $0[key] } }

    // MARK: settings stored with the session

    var look: Look { JSON.decode(Look.self, from: meta("look")) ?? Look() }
    var overlay: Overlay { JSON.decode(Overlay.self, from: meta("overlay")) ?? Overlay() }
    var export: ExportSettings { JSON.decode(ExportSettings.self, from: meta("export")) ?? ExportSettings() }

    /// Remember the last export settings so the next re-export starts from them.
    func remember(look: Look, overlay: Overlay, export: ExportSettings) {
        try? updateMeta(["look": JSON.object(look), "overlay": JSON.object(overlay), "export": JSON.object(export)])
    }

    // MARK: trim and cuts

    /// This session's trim and cuts, cleaned up (see Edit.swift). Empty means every frame.
    var edit: FrameEdit { FrameEdit.normalise(meta("edit")) }

    /// The frames the edit keeps, in order. Removed frames stay on disk; they are only left out of
    /// exports. Pass `frames` to filter a list you already have.
    func keptFrames(_ frames: [URL]? = nil) -> [URL] {
        let keep = edit.keeper()
        return (frames ?? self.frames()).filter { keep(Self.frameIndex($0.lastPathComponent)) }
    }

    // MARK: frames

    static func frameName(_ index: Int) -> String { String(format: "frame_%06d.jpg", index) }

    static func frameIndex(_ name: String) -> Int? {
        guard name.hasPrefix("frame_"), name.hasSuffix(".jpg") else { return nil }
        return Int(name.dropFirst(6).dropLast(4))
    }

    var framesDir: URL {
        let d = url.appendingPathComponent("frames", isDirectory: true)
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: d.path, isDirectory: &isDir) && isDir.boolValue ? d : url
    }

    /// Frame files sorted by index.
    func frames() -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: framesDir.path)) ?? []
        return names
            .compactMap { n in Self.frameIndex(n).map { ($0, n) } }
            .sorted { $0.0 < $1.0 }
            .map { framesDir.appendingPathComponent($0.1) }
    }

    func nextIndex() -> Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: framesDir.path)) ?? []
        return (names.compactMap(Self.frameIndex).max() ?? 0) + 1
    }

    func logFrame(index: Int, time: Double) throws {
        let line = "{\"i\": \(index), \"t\": \(String(format: "%.3f", time))}\n"
        let log = url.appendingPathComponent("frames.jsonl")
        let data = Data(line.utf8)
        if FileManager.default.fileExists(atPath: log.path) {
            let h = try FileHandle(forWritingTo: log)
            defer { try? h.close() }
            try h.seekToEnd()
            try h.write(contentsOf: data)
        } else {
            try data.write(to: log, options: .atomic)
        }
    }

    /// Frame index -> capture time. Sessions without a log fall back to file modification times.
    func timestamps() -> [Int: Double] {
        var out: [Int: Double] = [:]
        if let text = try? String(contentsOf: url.appendingPathComponent("frames.jsonl"), encoding: .utf8) {
            for line in text.split(whereSeparator: \.isNewline) {
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let i = (obj["i"] as? NSNumber)?.intValue,
                      let t = (obj["t"] as? NSNumber)?.doubleValue else { continue }
                out[i] = t
            }
        }
        if out.isEmpty {
            for f in frames() {
                if let i = Self.frameIndex(f.lastPathComponent),
                   let d = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate {
                    out[i] = d.timeIntervalSince1970
                }
            }
        }
        return out
    }

    // MARK: info

    var started: Double {
        if let t = (meta("started") as? NSNumber)?.doubleValue { return t }
        let d = (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate
        return (d ?? Date()).timeIntervalSince1970
    }

    var title: String {
        if let t = meta("title") as? String, !t.isEmpty { return t }
        return Fmt.sessionTitle.string(from: Date(timeIntervalSince1970: started))
    }

    func rename(_ title: String) {
        try? updateMeta(["title": title.trimmingCharacters(in: .whitespacesAndNewlines)])
    }

    func duration() -> Double {
        let ts = timestamps().values
        guard let lo = ts.min(), let hi = ts.max() else { return 0 }
        return hi - lo
    }

    /// Capture time of the newest frame, or nil when there are none.
    func lastShot() -> Double? { timestamps().values.max() }

    /// Whether session.json says the recording was finished. False while recording, and for a
    /// session the app was killed in the middle of.
    var hasEnded: Bool { (meta("ended") as? NSNumber) != nil }
    var hasMeta: Bool { withMeta { !$0.isEmpty } }

    // MARK: continuing

    /// First frame number of each continuation (see beginPart), sorted. Bad entries are skipped.
    func partStarts() -> [Int] {
        let parts = (meta("parts") as? [Any]) ?? []
        let starts = parts.compactMap { ($0 as? [String: Any]).flatMap { FrameEdit.whole($0["from_frame"]) } }
        return Set(starts.filter { $0 > 1 }).sorted()
    }

    /// Time actually spent recording: each part's own first-to-last span, added up, so the gap
    /// between a stop (or the app being closed) and carrying on isn't counted.
    func recordedSeconds() -> Double {
        let starts = partStarts()
        var spans: [Int: (Double, Double)] = [:]
        for (i, t) in timestamps() {
            let k = starts.filter { $0 <= i }.count
            let (lo, hi) = spans[k] ?? (t, t)
            spans[k] = (min(lo, t), max(hi, t))
        }
        return spans.values.reduce(0) { $0 + ($1.1 - $1.0) }
    }

    /// Mark this session as recording again, for carrying on into it. Port of the desktop begin_part.
    ///
    /// Written on top of session.json as it is on disk: "ended" goes back to null, a
    /// {"resumed", "from_frame"} entry is added to "parts", and a trim end is cleared (start and cuts
    /// stay) because it would leave every new frame out of the video. "started" is untouched.
    /// Returns the first new frame number and whether a trim end was cleared. Frames are never touched.
    func beginPart(now: Double = Date().timeIntervalSince1970) throws -> (first: Int, clearedEnd: Bool) {
        let disk = Self.readMeta(url)
        let first = nextIndex()
        var parts: [Any] = ((disk["parts"] as? [Any]) ?? []).filter { $0 is [String: Any] }
        // A decimal, so the file says 1797116185.751 like the desktop app's, not …750999.
        let resumed = NSDecimalNumber(string: String(format: "%.3f", now))
        parts.append(["resumed": resumed, "from_frame": first] as [String: Any])
        var keys: [String: Any?] = ["ended": nil, "parts": parts]
        var cleared = false
        if var edit = disk["edit"] as? [String: Any], FrameEdit.normalise(edit).end != nil {
            edit["end"] = NSNull()
            keys["edit"] = edit
            cleared = true
        }
        try updateMeta(keys)
        return (first, cleared)
    }

    func videos() -> [URL] {
        let fm = FileManager.default
        // Hidden files are skipped so an export still being written (.export-<UUID>.mp4) never shows up.
        let items = (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.contentModificationDateKey],
                                                 options: [.skipsHiddenFiles])) ?? []
        func date(_ u: URL) -> Date {
            (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
        }
        return items.filter { $0.pathExtension.lowercased() == "mp4" }.sorted { date($0) > date($1) }
    }

    func sizeBytes() -> Int64 {
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let f as URL in e {
            total += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        return total
    }

    func delete() throws {
        try FileManager.default.removeItem(at: url)
    }

    /// Whether removing a session can be undone here. The Mac has a Trash; iOS gives apps none.
    static var canTrash: Bool { Platform.isMac }

    /// Move the whole folder to the Trash, where it can be put back. Throws, and leaves the folder
    /// exactly where it is, when the Trash won't take it. macOS only.
    func trash() throws {
        #if os(macOS)
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        #else
        throw CocoaError(.featureUnsupported)
        #endif
    }
}

/// Every session in the timelapse folder, newest first.
@MainActor
final class SessionStore: ObservableObject {
    @Published private(set) var sessions: [Session] = []
    let root: URL

    init() {
        root = Self.defaultRoot()
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        reload()
        // A merge the app was killed in the middle of leaves a hidden half copy. Clear day-old ones.
        let root = self.root
        Task.detached(priority: .utility) { _ = Merge.cleanupStale(root: root) }
    }

    /// macOS: ~/Movies/rewnd (the sandbox's Movies entitlement covers it).
    /// iOS: Documents/Timelapses, visible in the Files app under "On My iPhone › rewnd" (or "On My iPad").
    static func defaultRoot() -> URL {
        let fm = FileManager.default
        #if os(macOS)
        if let movies = fm.urls(for: .moviesDirectory, in: .userDomainMask).first {
            let url = movies.appendingPathComponent("rewnd", isDirectory: true)
            if (try? fm.createDirectory(at: url, withIntermediateDirectories: true)) != nil { return url }
        }
        #endif
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        return docs.appendingPathComponent("Timelapses", isDirectory: true)
    }

    func reload() {
        let root = self.root
        Task.detached(priority: .userInitiated) {
            let found = Self.scan(root)
            await MainActor.run { self.sessions = found }
        }
    }

    nonisolated static func scan(_ root: URL) -> [Session] {
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey],
                                                options: [.skipsHiddenFiles])) ?? []
        var out: [Session] = []
        for d in dirs where (try? d.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            let hasMeta = fm.fileExists(atPath: d.appendingPathComponent("session.json").path)
            let s = Session.open(d)
            if hasMeta || !s.frames().isEmpty { out.append(s) }
        }
        return out.sorted { $0.started > $1.started }
    }

    /// Takes a session out of the library. On the Mac it goes to the Trash, where it can be put
    /// back; a folder the Trash won't take stays where it is. False when nothing was removed.
    @discardableResult
    func delete(_ s: Session) -> Bool {
        do {
            if Session.canTrash { try s.trash() } else { try s.delete() }
        } catch {
            return false
        }
        sessions.removeAll { $0 == s }
        return true
    }
}
