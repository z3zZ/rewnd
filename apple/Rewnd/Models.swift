import Foundation
import SwiftUI

// Settings mirror the desktop app's config.py, key for key (snake_case on disk), so a session's
// session.json means the same thing to both apps. Unknown keys are ignored and missing ones fall
// back to the defaults, in both directions.

struct Look: Codable, Equatable {
    var mirror = false
    var flip = false
    var rotate = 0              // 0 / 90 / 180 / 270, clockwise
    var brightness: Double = 0  // -100...100
    var contrast: Double = 0
    var saturation: Double = 0
    var warmth: Double = 0

    enum CodingKeys: String, CodingKey { case mirror, flip, rotate, brightness, contrast, saturation, warmth }

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Look()
        mirror = c.value(.mirror, d.mirror)
        flip = c.value(.flip, d.flip)
        rotate = c.value(.rotate, d.rotate)
        brightness = c.value(.brightness, d.brightness)
        contrast = c.value(.contrast, d.contrast)
        saturation = c.value(.saturation, d.saturation)
        warmth = c.value(.warmth, d.warmth)
    }
}

enum OverlayPosition: String, CaseIterable, Identifiable {
    case topLeft = "top-left", topRight = "top-right", bottomLeft = "bottom-left", bottomRight = "bottom-right"
    case topCenter = "top-center", bottomCenter = "bottom-center"
    var id: String { rawValue }
    var label: String {
        switch self {
        case .topLeft: return "Top left"
        case .topRight: return "Top right"
        case .bottomLeft: return "Bottom left"
        case .bottomRight: return "Bottom right"
        case .topCenter: return "Top centre"
        case .bottomCenter: return "Bottom centre"
        }
    }
}

struct Overlay: Codable, Equatable {
    var timer = true
    var timerPosition = "top-left"
    var clock = false
    var clockPosition = "top-right"
    var text = ""
    var textPosition = "bottom-left"
    var watermark = true
    var watermarkPosition = "bottom-right"
    var scale: Double = 1
    var accent = Theme.accentHex
    var textColor = Theme.accentHex
    var pillOpacity: Double = 0.55

    enum CodingKeys: String, CodingKey {
        case timer, timerPosition, clock, clockPosition, text, textPosition, watermark, watermarkPosition
        case scale, accent, textColor, pillOpacity
    }

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Overlay()
        timer = c.value(.timer, d.timer)
        timerPosition = c.value(.timerPosition, d.timerPosition)
        clock = c.value(.clock, d.clock)
        clockPosition = c.value(.clockPosition, d.clockPosition)
        text = c.value(.text, d.text)
        textPosition = c.value(.textPosition, d.textPosition)
        watermark = c.value(.watermark, d.watermark)
        watermarkPosition = c.value(.watermarkPosition, d.watermarkPosition)
        scale = c.value(.scale, d.scale)
        accent = c.value(.accent, d.accent)
        textColor = c.value(.textColor, d.textColor)
        pillOpacity = c.value(.pillOpacity, d.pillOpacity)
    }
}

enum Aspect: String, CaseIterable, Identifiable {
    case original, wide = "16:9", tall = "9:16", square = "1:1", portrait = "4:5"
    var id: String { rawValue }
    var label: String { self == .original ? "Original" : rawValue }
    /// width / height, or nil to keep the camera's shape.
    var ratio: CGFloat? {
        switch self {
        case .original: return nil
        case .wide: return 16.0 / 9.0
        case .tall: return 9.0 / 16.0
        case .square: return 1
        case .portrait: return 4.0 / 5.0
        }
    }
}

struct ExportSettings: Codable, Equatable {
    var aspect = "original"     // the app always keeps the camera's shape; see init(from:)
    var fit = "crop"            // crop | blur
    var cropOffset: Double = 0  // -1...1, slides the crop window along the long axis
    var lengthMode = "target"   // target | fps (every frame)
    var targetSeconds: Double = 30
    var fps = 30
    var size = 1080             // short side in pixels; 0 = source size
    var quality = "high"        // high | balanced | small
    var holdEnd: Double = 1.5

    enum CodingKeys: String, CodingKey {
        case aspect, fit, cropOffset, lengthMode, targetSeconds, fps, size, quality, holdEnd
    }

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ExportSettings()
        // The video keeps the camera's own shape. Older settings and sessions from the desktop app
        // may carry a crop (9:16 and so on); it is dropped here so every screen agrees.
        aspect = d.aspect
        fit = c.value(.fit, d.fit)
        cropOffset = c.value(.cropOffset, d.cropOffset)
        lengthMode = c.value(.lengthMode, d.lengthMode)
        targetSeconds = c.value(.targetSeconds, d.targetSeconds)
        fps = c.value(.fps, d.fps)
        size = c.value(.size, d.size)
        quality = c.value(.quality, d.quality)
        holdEnd = c.value(.holdEnd, d.holdEnd)
    }

    var aspectValue: Aspect { Aspect(rawValue: aspect) ?? .original }
}

/// Everything the app remembers between launches.
struct Prefs: Codable, Equatable {
    var cameraID: String?
    var interval: Double = 10
    var keepAwake = true
    var autoStopMinutes = 0      // 0 = never
    var autoExport = true
    var lockCamera = false       // lock focus and exposure once the shot looks right
    var exposureBias: Double = 0 // iOS only, in stops
    var checkUpdates = true
    var skipVersion = ""
    var look = Look()
    var overlay = Overlay()
    var export = ExportSettings()

    enum CodingKeys: String, CodingKey {
        // "cameraId" because snake_case round-trips camera_id back to cameraId, not cameraID.
        case cameraID = "cameraId", interval, keepAwake, autoStopMinutes, autoExport, lockCamera, exposureBias
        case checkUpdates, skipVersion, look, overlay, export
    }

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Prefs()
        cameraID = c.value(.cameraID, d.cameraID)
        interval = c.value(.interval, d.interval)
        keepAwake = c.value(.keepAwake, d.keepAwake)
        autoStopMinutes = c.value(.autoStopMinutes, d.autoStopMinutes)
        autoExport = c.value(.autoExport, d.autoExport)
        lockCamera = c.value(.lockCamera, d.lockCamera)
        exposureBias = c.value(.exposureBias, d.exposureBias)
        checkUpdates = c.value(.checkUpdates, d.checkUpdates)
        skipVersion = c.value(.skipVersion, d.skipVersion)
        look = c.value(.look, d.look)
        overlay = c.value(.overlay, d.overlay)
        export = c.value(.export, d.export)
    }
}

enum JSON {
    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.keyEncodingStrategy = .convertToSnakeCase
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()

    /// Codable value -> plain JSON object, for mixing into session.json without losing other keys.
    static func object<T: Encodable>(_ value: T) -> Any? {
        guard let data = try? encoder.encode(value) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    static func decode<T: Decodable>(_ type: T.Type, from object: Any?) -> T? {
        guard let object, JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return try? decoder.decode(type, from: data)
    }
}

@MainActor
final class AppSettings: ObservableObject {
    private static let key = "rewnd.prefs"

    @Published var prefs: Prefs {
        didSet { if prefs != oldValue { save() } }
    }

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let p = try? JSON.decoder.decode(Prefs.self, from: data) {
            prefs = p
        } else {
            prefs = Prefs()
        }
        #if os(iOS)
        // Rotation follows the device on iOS; clear a manual value left over from an earlier build.
        prefs.look.rotate = 0
        #endif
    }

    private func save() {
        if let data = try? JSON.encoder.encode(prefs) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }
}
