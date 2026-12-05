import Foundation

/// One recording: a folder with frames/frame_000001.jpg…, a frames.jsonl log of capture times
/// and session.json. Identical layout to the desktop app (rewnd/session.py), so a session folder
/// copied between a Mac and a PC opens and re-exports in either.
final class Session: Identifiable, Hashable, @unchecked Sendable {
    let url: URL
    private let lock = NSLock()
    private var _meta: [String: Any]

    var id: URL { url }

    init(url: URL, meta: [String: Any]) {
        self.url = url
        self._meta = meta
    }

    static func == (a: Session, b: Session) -> Bool { a.url == b.url }
    func hash(into h: inout Hasher) { h.combine(url) }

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

    func saveMeta() throws {
        let snapshot = withMeta { $0 }
        let data = try JSONSerialization.data(withJSONObject: snapshot, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url.appendingPathComponent("session.json"), options: .atomic)
    }

    private func withMeta<T>(_ body: (inout [String: Any]) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body(&_meta)
    }

    func meta(_ key: String) -> Any? { withMeta { $0[key] } }
    func setMeta(_ key: String, _ value: Any?) { withMeta { $0[key] = value ?? NSNull() } }

    // MARK: settings stored with the session

    var look: Look { JSON.decode(Look.self, from: meta("look")) ?? Look() }
    var overlay: Overlay { JSON.decode(Overlay.self, from: meta("overlay")) ?? Overlay() }
    var export: ExportSettings { JSON.decode(ExportSettings.self, from: meta("export")) ?? ExportSettings() }

    /// Remember the last export settings so the next re-export starts from them.
    func remember(look: Look, overlay: Overlay, export: ExportSettings) {
        setMeta("look", JSON.object(look))
        setMeta("overlay", JSON.object(overlay))
        setMeta("export", JSON.object(export))
        try? saveMeta()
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
        setMeta("title", title.trimmingCharacters(in: .whitespacesAndNewlines))
        try? saveMeta()
    }

    func duration() -> Double {
        let ts = timestamps().values
        guard let lo = ts.min(), let hi = ts.max() else { return 0 }
        return hi - lo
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

    func delete(_ s: Session) {
        try? s.delete()
        sessions.removeAll { $0 == s }
    }
}
