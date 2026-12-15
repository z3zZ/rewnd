import SwiftUI
import CoreText
import ImageIO
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Brand

/// rewnd.dev look: near-black surfaces, magenta accent, JetBrains Mono for numbers and the
/// wordmark, Atkinson Hyperlegible Next for text. Same values as the desktop app's theme.py.
enum Theme {
    static let bg = Color(hex: 0x0A0A0A)
    static let surface = Color(hex: 0x131313)
    static let raised = Color(hex: 0x1C1C1C)
    static let line = Color.white.opacity(0.08)
    static let text = Color(hex: 0xF2F2F2)
    static let muted = Color(hex: 0x8C8C8C)
    static let accent = Color(hex: 0xF52798)
    static let accentHex = "#F52798"

    static func mono(_ size: CGFloat, bold: Bool = false) -> Font {
        Fonts.registered ? .custom(bold ? "JetBrainsMono-Bold" : "JetBrainsMono-Medium", size: size)
                         : .system(size: size, weight: bold ? .bold : .medium, design: .monospaced)
    }

    static func sans(_ size: CGFloat, semibold: Bool = false) -> Font {
        Fonts.registered ? .custom(semibold ? "AtkinsonHyperlegibleNext-SemiBold" : "AtkinsonHyperlegibleNext-Regular", size: size)
                         : .system(size: size, weight: semibold ? .semibold : .regular)
    }
}

enum Fonts {
    private(set) static var registered = false

    /// Registers the bundled fonts for this process, so no Info.plist font keys are needed.
    static func register() {
        guard !registered else { return }
        let urls = Bundle.main.urls(forResourcesWithExtension: "ttf", subdirectory: nil) ?? []
        for url in urls {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
        registered = !urls.isEmpty
    }

    static func ctFont(mono: Bool, size: CGFloat) -> CTFont {
        let name = mono ? "JetBrainsMono-Bold" : "AtkinsonHyperlegibleNext-SemiBold"
        let font = CTFontCreateWithName(name as CFString, size, nil)
        // CoreText substitutes a fallback when the name isn't registered; that's fine for overlays.
        return font
    }
}

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: opacity)
    }
}

/// "#F52798" -> CGColor, falling back to the brand magenta.
func cgColor(hex: String, alpha: CGFloat = 1) -> CGColor {
    var s = hex.trimmingCharacters(in: .whitespaces)
    if s.hasPrefix("#") { s.removeFirst() }
    guard s.count == 6, let v = UInt32(s, radix: 16) else {
        return CGColor(srgbRed: 245 / 255, green: 39 / 255, blue: 152 / 255, alpha: alpha)
    }
    return CGColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255,
                   green: CGFloat((v >> 8) & 0xFF) / 255,
                   blue: CGFloat(v & 0xFF) / 255,
                   alpha: alpha)
}

/// The "rewnd" wordmark with the vowel in the accent colour.
struct Wordmark: View {
    var size: CGFloat = 20
    var body: some View {
        HStack(spacing: 0) {
            Text("r")
            Text("e").foregroundStyle(Theme.accent)
            Text("wnd")
        }
        .font(Theme.mono(size, bold: true))
        .foregroundStyle(Theme.text)
    }
}

/// The double-chevron rewind mark from assets/logo.svg.
struct RewindMark: View {
    var size: CGFloat = 18
    var body: some View {
        Canvas { ctx, sz in
            let k = sz.width / 24
            var p = Path()
            p.move(to: CGPoint(x: 11 * k, y: 6 * k)); p.addLine(to: CGPoint(x: 5 * k, y: 12 * k)); p.addLine(to: CGPoint(x: 11 * k, y: 18 * k))
            p.move(to: CGPoint(x: 19 * k, y: 6 * k)); p.addLine(to: CGPoint(x: 13 * k, y: 12 * k)); p.addLine(to: CGPoint(x: 19 * k, y: 18 * k))
            ctx.stroke(p, with: .color(Theme.accent), style: StrokeStyle(lineWidth: 2.6 * k, lineCap: .round, lineJoin: .round))
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Formatting

enum Fmt {
    /// "1 shot", "12 shots"
    static func shots(_ n: Int) -> String { "\(n) shot\(n == 1 ? "" : "s")" }

    static func elapsed(_ seconds: Double) -> String {
        let s = max(0, Int(seconds))
        return String(format: "%02d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
    }

    static func short(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded()))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m \(s % 60)s" }
        return "\(s / 3600)h \((s % 3600) / 60)m"
    }

    static func bytes(_ n: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }

    static let clock: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "EEE dd MMM · HH:mm"
        return f
    }()

    static let sessionTitle: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "EEE dd MMM, HH:mm"
        return f
    }()

    static let folderName: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return f
    }()
}

// MARK: - Platform helpers

@MainActor
final class KeepAwake {
    #if os(macOS)
    private var activity: NSObjectProtocol?
    #endif

    func begin() {
        #if os(macOS)
        if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled, .userInitiated],
                reason: "Recording a timelapse")
        }
        #else
        UIApplication.shared.isIdleTimerDisabled = true
        #endif
    }

    func end() {
        #if os(macOS)
        if let a = activity { ProcessInfo.processInfo.endActivity(a) }
        activity = nil
        #else
        UIApplication.shared.isIdleTimerDisabled = false
        #endif
    }
}

enum Platform {
    static var isMac: Bool {
        #if os(macOS)
        return true
        #else
        return false
        #endif
    }

    @MainActor static func reveal(_ url: URL) {
        #if os(macOS)
        NSWorkspace.shared.activateFileViewerSelecting([url])
        #endif
    }

    @MainActor static func open(_ url: URL) {
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #else
        UIApplication.shared.open(url)
        #endif
    }

    static func freeSpace(at url: URL) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    static let isUnderTest = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }
}

/// Small JPEG thumbnail straight from disk, without decoding the full frame.
func loadThumbnail(_ url: URL, maxPixel: Int = 640) -> CGImage? {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    let opts: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixel,
    ]
    return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
}

/// Pixel size of an image file from its header, without decoding it.
func imageSize(_ url: URL) -> CGSize? {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
          let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
          let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
          let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue, w > 0, h > 0 else { return nil }
    return CGSize(width: w, height: h)
}

// MARK: - Lenient decoding

extension KeyedDecodingContainer {
    /// The value for `key`, or `fallback` when it's missing or the wrong type. Sessions written by
    /// the desktop app (or older versions of this one) always open, whatever keys they carry.
    func value<T: Decodable>(_ key: Key, _ fallback: T) -> T {
        (try? decodeIfPresent(T.self, forKey: key)) ?? fallback
    }
}
