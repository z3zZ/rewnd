import Foundation

/// Looks up rewnd's App Store listing and reports a newer version than the one running.
///
/// The desktop builds check GitHub releases (rewnd/updates.py). App Store builds must update
/// through the App Store, so this checks Apple's public lookup API and links to the listing
/// instead. Until the app is live the lookup returns nothing and no notice is shown. Never throws:
/// no network or a bad reply just means "no update this time".
struct AppUpdate: Equatable {
    let version: String
    let url: URL
    let notes: String
}

enum UpdateChecker {
    static let bundleID = "dev.rewnd.app"

    static func check(current: String, skip: String) async -> AppUpdate? {
        guard var comps = URLComponents(string: "https://itunes.apple.com/lookup") else { return nil }
        comps.queryItems = [
            URLQueryItem(name: "bundleId", value: bundleID),
            URLQueryItem(name: "country", value: Locale.current.region?.identifier ?? "gb"),
            URLQueryItem(name: "t", value: String(Int(Date().timeIntervalSince1970))),  // dodge stale caches
        ]
        guard let url = comps.url else { return nil }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let reply = try? await URLSession.shared.data(for: req),
              let obj = try? JSONSerialization.jsonObject(with: reply.0) as? [String: Any],
              let results = obj["results"] as? [[String: Any]],
              let app = results.first(where: { kind($0) }) ?? results.first,
              let version = app["version"] as? String,
              let link = (app["trackViewUrl"] as? String).flatMap(URL.init(string:))
        else { return nil }

        guard isNewer(version, than: current) else { return nil }
        if !skip.isEmpty, parse(skip) == parse(version) { return nil }
        let notes = (app["releaseNotes"] as? String)?
            .split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return AppUpdate(version: version, url: link, notes: notes)
    }

    private static func kind(_ app: [String: Any]) -> Bool {
        #if os(macOS)
        return (app["kind"] as? String) == "mac-software"
        #else
        return (app["kind"] as? String) == "software"
        #endif
    }

    /// "v1.2.10" -> [1, 2, 10]; trailing zeros dropped so 1.0 == 1.0.0. Same rules as updates.py.
    static func parse(_ v: String) -> [Int] {
        let core = v.trimmingCharacters(in: .whitespaces)
            .drop(while: { $0 == "v" || $0 == "V" })
            .split(separator: "-").first.map(String.init) ?? ""
        var nums = core.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        while nums.count > 1, nums.last == 0 { nums.removeLast() }
        return nums
    }

    static func isNewer(_ latest: String, than current: String) -> Bool {
        let a = parse(latest), b = parse(current)
        guard !a.isEmpty else { return false }
        return a.lexicographicallyPrecedes(b) == false && a != b
    }
}
