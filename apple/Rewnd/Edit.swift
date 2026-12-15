import Foundation

/// Which frames go into the video: a session's non-destructive trim and cuts. Port of rewnd/edit.py.
///
/// session.json can carry {"edit": {"start": n | null, "end": n | null, "cuts": [[a, b], ...]}}. The
/// numbers are the ones in the frame file names and every range is inclusive. An edit only chooses
/// which frames the exporter reads; nothing here touches a frame on disk, so it can always be undone.
///
/// A damaged edit never breaks an export: values that aren't whole numbers are ignored, reversed
/// ranges are swapped, overlapping cuts are merged, and a missing or unreadable edit means every
/// frame. A nil end means "through the last frame", so a session still recording keeps its new frames.
struct FrameEdit: Equatable, Sendable {
    var start: Int?
    var end: Int?
    var cuts: [ClosedRange<Int>] = []

    var isEmpty: Bool { start == nil && end == nil && cuts.isEmpty }

    /// A whole number from JSON, or nil. Booleans are numbers to JSONSerialization but never frames.
    static func whole(_ v: Any?) -> Int? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        guard d.isFinite, d == d.rounded(), abs(d) < 9e15 else { return nil }
        return Int(d)
    }

    /// Sorted, with overlapping and touching ranges joined: 5…9, 8…12, 13…14 -> 5…14.
    static func merge(_ cuts: [ClosedRange<Int>]) -> [ClosedRange<Int>] {
        var out: [ClosedRange<Int>] = []
        for c in cuts.sorted(by: { ($0.lowerBound, $0.upperBound) < ($1.lowerBound, $1.upperBound) }) {
            if let last = out.last, c.lowerBound <= last.upperBound + 1 {
                out[out.count - 1] = last.lowerBound...max(last.upperBound, c.upperBound)
            } else {
                out.append(c)
            }
        }
        return out
    }

    /// A clean edit from whatever session.json holds. Anything unusable is dropped, not guessed at.
    static func normalise(_ raw: Any?) -> FrameEdit {
        guard let d = raw as? [String: Any] else { return FrameEdit() }
        var pairs: [(Int, Int)] = []
        for c in (d["cuts"] as? [Any]) ?? [] {
            let a: Int?, b: Int?
            if let pair = c as? [Any] {
                guard pair.count == 2 else { continue }
                a = whole(pair[0]); b = whole(pair[1])
            } else {
                a = whole(c); b = a   // a bare number is a one-frame cut
            }
            if let a, let b { pairs.append((a, b)) }
        }
        return clean(start: whole(d["start"]), end: whole(d["end"]), cuts: pairs)
    }

    private static func clean(start: Int?, end: Int?, cuts: [(Int, Int)]) -> FrameEdit {
        var s = start.flatMap { $0 > 1 ? $0 : nil }    // starting at frame 1 is no trim
        var e = end.flatMap { $0 >= 1 ? $0 : nil }
        if let a = s, let b = e, a > b { s = b; e = a }
        var ranges: [ClosedRange<Int>] = []
        for (a, b) in cuts {
            let lo = min(a, b), hi = max(a, b)
            if hi < 1 { continue }
            ranges.append(max(1, lo)...hi)
        }
        return FrameEdit(start: s, end: e, cuts: merge(ranges))
    }

    var normalised: FrameEdit {
        Self.clean(start: start, end: end, cuts: cuts.map { ($0.lowerBound, $0.upperBound) })
    }

    /// The form session.json stores, the same one the desktop app writes.
    var json: [String: Any] {
        ["start": start.map { $0 as Any } ?? NSNull(),
         "end": end.map { $0 as Any } ?? NSNull(),
         "cuts": cuts.map { [$0.lowerBound, $0.upperBound] }]
    }

    /// keep(frame number) for this edit. A frame whose name carries no number can't be addressed by
    /// an edit, so it is always kept.
    func keeper() -> (Int?) -> Bool {
        let e = normalised
        let lo = e.start ?? 1, hi = e.end, cuts = e.cuts
        return { n in
            guard let n else { return true }
            if n < lo { return false }
            if let hi, n > hi { return false }
            // last cut starting at or before n
            var a = 0, b = cuts.count
            while a < b {
                let m = (a + b) / 2
                if cuts[m].lowerBound <= n { a = m + 1 } else { b = m }
            }
            return a == 0 || n > cuts[a - 1].upperBound
        }
    }

    func keptMask(_ numbers: [Int?]) -> [Bool] {
        let keep = keeper()
        return numbers.map(keep)
    }

    /// (first, last) list indexes of each run of entries equal to `value`; removed stretches by default.
    static func runs(_ mask: [Bool], value: Bool = false) -> [ClosedRange<Int>] {
        var out: [ClosedRange<Int>] = []
        var begin: Int?
        for (i, m) in mask.enumerated() {
            if m == value, begin == nil { begin = i }
            else if m != value, let b = begin { out.append(b...(i - 1)); begin = nil }
        }
        if let b = begin { out.append(b...(mask.count - 1)) }
        return out
    }

    /// Recorded time the kept frames cover: the gaps between neighbouring frames that are both kept.
    static func keptSeconds(_ numbers: [Int?], stamps: [Int: Double], mask: [Bool]) -> Double {
        var total = 0.0
        var prev: Double?
        for (n, k) in zip(numbers, mask) {
            let t = (k ? n : nil).flatMap { stamps[$0] }
            if let t, let prev { total += max(0, t - prev) }
            prev = t
        }
        return total
    }

    // MARK: changes the export screen makes

    /// Trim the start to frame n (nil clears it). A start past the end clears the end.
    func withStart(_ n: Int?) -> FrameEdit {
        var e = normalised
        e.start = n
        if let n, let end = e.end, n > end { e.end = nil }
        return e.normalised
    }

    /// Trim the end to frame n (nil clears it). An end before the start clears the start.
    func withEnd(_ n: Int?) -> FrameEdit {
        var e = normalised
        e.end = n
        if let n, let start = e.start, n < start { e.start = nil }
        return e.normalised
    }

    func withCut(_ a: Int, _ b: Int) -> FrameEdit {
        let e = normalised
        return Self.clean(start: e.start, end: e.end,
                          cuts: e.cuts.map { ($0.lowerBound, $0.upperBound) } + [(a, b)])
    }

    func withoutCut(_ i: Int) -> FrameEdit {
        var e = normalised
        if e.cuts.indices.contains(i) { e.cuts.remove(at: i) }
        return e
    }

    /// Replace every cut, as the typed field does. The trim is kept.
    func withCuts(_ cuts: [ClosedRange<Int>]) -> FrameEdit {
        var e = normalised
        e.cuts = cuts
        return e.normalised
    }

    // MARK: the typed "remove shots" field (Mac)

    struct RangeError: LocalizedError, Equatable {
        let message: String
        var errorDescription: String? { message }
    }

    /// Cuts from text like "120-180, 400, 950-". Port of parse_ranges in rewnd/edit.py.
    ///
    /// "950-" runs to the last frame and "-50" from the first. Numbers can be split by commas,
    /// semicolons or spaces; "–", "—", ".." and "to" work as dashes. Ranges may be written backwards.
    static func parseRanges(_ text: String, last: Int? = nil) throws -> [ClosedRange<Int>] {
        let flat = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: #"\s*(?:-|–|—|\.\.|\bto\b)\s*"#, with: "-", options: .regularExpression)
        let digits = Set("0123456789")
        var cuts: [ClosedRange<Int>] = []
        for tok in flat.split(whereSeparator: { $0 == "," || $0 == ";" || $0.isWhitespace }).map(String.init) {
            let parts = tok.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
            let unreadable = RangeError(message: "Can't read “\(tok)”. Try 120-180, 400")
            guard parts.count <= 2, parts.allSatisfy({ $0.allSatisfy(digits.contains) }),
                  parts.contains(where: { !$0.isEmpty }) else { throw unreadable }
            let ranged = parts.count == 2
            func number(_ s: String) throws -> Int {
                guard let n = Int(s) else { throw unreadable }   // too long to be a frame number
                return n
            }
            var a = parts[0].isEmpty ? 1 : try number(parts[0])
            var b = a
            if ranged {
                if !parts[1].isEmpty { b = try number(parts[1]) }
                else if let last { b = last }
                else { throw RangeError(message: "“\(tok)” needs an end shot") }
            }
            if a > b { swap(&a, &b) }
            if a < 1 { throw RangeError(message: "Shots start at 1") }
            if let last, b > last { throw RangeError(message: "There's no shot \(b). The last is \(last)") }
            cuts.append(a...b)
        }
        return merge(cuts)
    }

    /// The field's form of a list of cuts: 120…180, 400…400 -> "120-180, 400".
    static func formatRanges(_ cuts: [ClosedRange<Int>]) -> String {
        merge(cuts).map { $0.count == 1 ? "\($0.lowerBound)" : "\($0.lowerBound)-\($0.upperBound)" }
            .joined(separator: ", ")
    }
}
