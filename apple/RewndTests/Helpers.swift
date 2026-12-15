import XCTest
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import rewnd

/// A scratch sessions folder per test, removed afterwards.
class SessionTestCase: XCTestCase {
    var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("rewnd-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// A small real JPEG. `shade` makes each one's bytes different, so a copy can be told apart.
    static func jpeg(width: Int = 32, height: Int = 18, shade: Int = 0) -> Data {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(srgbRed: CGFloat(shade % 251) / 251, green: CGFloat(shade % 13) / 13, blue: 0.4, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: shade % width, y: shade % height, width: 3, height: 3))
        let data = NSMutableData()
        let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        CGImageDestinationFinalize(dest)
        // A trailing marker comment keeps every frame's bytes unique whatever the encoder does.
        return (data as Data) + Data("rewnd-\(shade)".utf8)
    }

    /// A session folder the way the recorder leaves one. `meta` is merged over the defaults.
    @discardableResult
    func makeSession(_ name: String, frames n: Int = 0, first: Int = 1, t0: Double = 1_797_000_000,
                     interval: Double = 10, size: (Int, Int) = (32, 18), meta: [String: Any] = [:],
                     log: Bool = true) throws -> Session {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url.appendingPathComponent("frames"), withIntermediateDirectories: true)
        var m: [String: Any] = ["app": "rewnd", "version": 1, "title": "", "started": t0, "ended": NSNull(),
                                "interval": interval]
        m.merge(meta) { _, new in new }
        let data = try JSONSerialization.data(withJSONObject: m, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url.appendingPathComponent("session.json"))
        let s = Session.open(url)
        try addFrames(s, first: first, count: n, t0: t0, interval: interval, size: size, log: log)
        return s
    }

    func addFrames(_ s: Session, first: Int, count n: Int, t0: Double, interval: Double = 10,
                   size: (Int, Int) = (32, 18), log: Bool = true) throws {
        for k in 0..<n {
            let i = first + k
            let salt = abs(s.url.lastPathComponent.hashValue % 1000)
            try Self.jpeg(width: size.0, height: size.1, shade: i * 7 + salt)
                .write(to: s.framesDir.appendingPathComponent(Session.frameName(i)))
            if log { try s.logFrame(index: i, time: t0 + Double(k) * interval) }
        }
    }

    func numbers(_ frames: [URL]) -> [Int] { frames.compactMap { Session.frameIndex($0.lastPathComponent) } }

    /// Every file under a folder with its bytes, to prove something was left exactly as it was.
    func snapshot(_ url: URL) -> [String: Data] {
        var out: [String: Data] = [:]
        let base = url.resolvingSymlinksInPath().path
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey]) else { return out }
        for case let f as URL in e where (try? f.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
            out[String(f.resolvingSymlinksInPath().path.dropFirst(base.count))] = try? Data(contentsOf: f)
        }
        return out
    }

    func diskMeta(_ s: Session) -> [String: Any] { Session.readMeta(s.url) }
}
