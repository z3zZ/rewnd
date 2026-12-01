import Foundation
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreGraphics
import CoreText
import CoreVideo
import ImageIO
import UniformTypeIdentifiers

/// One pipeline for the live preview and the export, so what you see while recording is what the
/// video looks like: orient → colour → frame to the aspect → overlays. Same order as imaging.py.
final class Renderer: @unchecked Sendable {
    static let shared = Renderer()

    let context = CIContext(options: [.cacheIntermediates: false, .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    // MARK: stages

    func orient(_ image: CIImage, _ look: Look) -> CIImage {
        var img = image.normalized()
        if look.mirror { img = img.oriented(.upMirrored).normalized() }
        if look.flip { img = img.oriented(.downMirrored).normalized() }
        switch ((look.rotate % 360) + 360) % 360 {
        case 90: img = img.oriented(.right).normalized()
        case 180: img = img.oriented(.down).normalized()
        case 270: img = img.oriented(.left).normalized()
        default: break
        }
        return img
    }

    func adjust(_ image: CIImage, _ look: Look) -> CIImage {
        var img = image
        if look.brightness != 0 || look.contrast != 0 || look.saturation != 0 {
            let f = CIFilter.colorControls()
            f.inputImage = img
            f.brightness = Float(look.brightness / 100 * 0.25)
            f.contrast = Float(1 + look.contrast / 100 * 0.5)
            f.saturation = Float(max(0, 1 + look.saturation / 100))
            img = f.outputImage ?? img
        }
        if look.warmth != 0 {
            let f = CIFilter.temperatureAndTint()
            f.inputImage = img
            f.neutral = CIVector(x: 6500, y: 0)
            // Telling Core Image the light is cooler than it is warms the picture up.
            f.targetNeutral = CIVector(x: 6500 - look.warmth * 30, y: 0)
            img = f.outputImage ?? img
        }
        return img.cropped(to: image.extent)
    }

    /// Final video size for a source frame (after orientation). Port of imaging.output_size.
    static func outputSize(source: CGSize, aspect: Aspect, size: Int) -> CGSize {
        var w = source.width, h = source.height
        if let r = aspect.ratio {
            if source.width / source.height > r { h = source.height; w = h * r }
            else { w = source.width; h = w / r }
        }
        if size > 0 {
            let k = CGFloat(size) / min(w, h)
            if k < 1 || aspect.ratio != nil { w *= k; h *= k }
        }
        func even(_ v: CGFloat) -> CGFloat { let n = Int(v.rounded()); return CGFloat(max(2, n - n % 2)) }
        return CGSize(width: even(w), height: even(h))
    }

    /// Fill an out-sized canvas from the image, by cropping or by fitting over a blurred copy.
    func frame(_ image: CIImage, to out: CGSize, fit: String, offset: Double) -> CIImage {
        let img = image.normalized()
        let src = img.extent.size
        let canvas = CGRect(origin: .zero, size: out)

        func cover(_ i: CIImage) -> CIImage {
            let s = max(out.width / src.width, out.height / src.height)
            let scaled = scale(i, s)
            let sw = src.width * s, sh = src.height * s
            let slackX = max(0, sw - out.width), slackY = max(0, sh - out.height)
            let off = CGFloat(offset.clamped(to: -1...1))
            let x0 = (slackX / 2 + off * slackX / 2).clamped(to: 0...slackX)
            // offset runs top → bottom like the desktop app; Core Image's y axis points up.
            let y0 = slackY - (slackY / 2 + off * slackY / 2).clamped(to: 0...slackY)
            return scaled.transformed(by: CGAffineTransform(translationX: -x0, y: -y0)).cropped(to: canvas)
        }

        if fit != "blur" || abs(src.width / src.height - out.width / out.height) < 0.01 {
            return cover(img)
        }
        let bg = cover(img)
            .clampedToExtent()
            .applyingGaussianBlur(sigma: Double(max(out.width, out.height) / 40))
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0.55, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: 0.55, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 0.55, w: 0),
            ])
            .cropped(to: canvas)
        let k = min(out.width / src.width, out.height / src.height)
        let fg = scale(img, k)
            .transformed(by: CGAffineTransform(translationX: (out.width - src.width * k) / 2,
                                               y: (out.height - src.height * k) / 2))
        return fg.composited(over: bg).cropped(to: canvas)
    }

    private func scale(_ img: CIImage, _ s: CGFloat) -> CIImage {
        if abs(s - 1) < 0.0001 { return img }
        if s < 1 {   // Lanczos for downscaling, so 4K → 1080p stays sharp without shimmering
            let f = CIFilter.lanczosScaleTransform()
            f.inputImage = img
            f.scale = Float(s)
            f.aspectRatio = 1
            if let o = f.outputImage { return o.normalized() }
        }
        return img.transformed(by: CGAffineTransform(scaleX: s, y: s))
    }

    /// Everything but the overlays, as a CIImage of exactly `out` size at the origin.
    func compose(_ raw: CIImage, look: Look, export: ExportSettings, out: CGSize) -> CIImage {
        let img = adjust(orient(raw, look), look)
        return frame(img, to: out, fit: export.fit, offset: export.cropOffset)
    }

    // MARK: rendering targets

    /// Renders a finished frame (with overlays) into a BGRA pixel buffer — the export path.
    func render(_ raw: CIImage, look: Look, export: ExportSettings, overlay: Overlay?,
                elapsed: Double, wall: Date?, into pb: CVPixelBuffer) {
        let out = CGSize(width: CVPixelBufferGetWidth(pb), height: CVPixelBufferGetHeight(pb))
        let img = compose(raw, look: look, export: export, out: out)
        context.render(img, to: pb, bounds: CGRect(origin: .zero, size: out), colorSpace: colorSpace)
        guard let overlay else { return }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb),
                                  width: Int(out.width), height: Int(out.height), bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: colorSpace,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return }
        OverlayPainter.draw(in: ctx, size: out, overlay: overlay, elapsed: elapsed, wall: wall)
    }

    /// Renders a finished frame to a CGImage — the preview and thumbnail path.
    func image(_ raw: CIImage, look: Look, export: ExportSettings, overlay: Overlay?,
               elapsed: Double, wall: Date?, maxShortSide: CGFloat) -> CGImage? {
        let oriented = orient(raw, look).extent.size
        guard oriented.width > 0, oriented.height > 0 else { return nil }
        var out = Self.outputSize(source: oriented, aspect: export.aspectValue, size: 0)
        let k = min(1, maxShortSide / min(out.width, out.height))
        out = CGSize(width: max(2, (out.width * k).rounded()), height: max(2, (out.height * k).rounded()))
        let img = compose(raw, look: look, export: export, out: out)
        guard let ctx = CGContext(data: nil, width: Int(out.width), height: Int(out.height), bitsPerComponent: 8,
                                  bytesPerRow: 0, space: colorSpace,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
              let base = context.createCGImage(img, from: CGRect(origin: .zero, size: out), format: .BGRA8, colorSpace: colorSpace)
        else { return nil }
        ctx.draw(base, in: CGRect(origin: .zero, size: out))
        if let overlay {
            OverlayPainter.draw(in: ctx, size: out, overlay: overlay, elapsed: elapsed, wall: wall)
        }
        return ctx.makeImage()
    }

    /// The raw camera frame as a JPEG, for frames/frame_NNNNNN.jpg. Raw on purpose: every look and
    /// framing choice is applied at export, so any session can be re-exported differently later.
    func jpeg(_ raw: CIImage, quality: Double = 0.93) -> Data? {
        context.jpegRepresentation(of: raw.normalized(), colorSpace: colorSpace,
                                   options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality])
    }

    static func loadFrame(_ url: URL) -> CIImage? {
        CIImage(contentsOf: url, options: [.applyOrientationProperty: true])
    }
}

extension CIImage {
    /// Same picture with its extent moved to the origin.
    func normalized() -> CIImage {
        let e = extent
        if e.origin == .zero { return self }
        return transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
    }
}

// MARK: - Overlays

/// Draws the overlay "pills" (stopwatch, clock, caption, rewnd tag) the way imaging.py does:
/// rounded dark pills, a dot or the rewind chevrons in the primary colour, text in the secondary.
enum OverlayPainter {
    private struct Item {
        var position: String
        var text: String
        var mono: Bool
        var dot = false
        var chevrons = false
        var wordmark = false
        var small = false
    }

    static func draw(in ctx: CGContext, size: CGSize, overlay ov: Overlay, elapsed: Double, wall: Date?) {
        var items: [Item] = []
        if ov.timer { items.append(Item(position: ov.timerPosition, text: Fmt.elapsed(elapsed), mono: true, dot: true)) }
        if ov.clock { items.append(Item(position: ov.clockPosition, text: wall.map { Fmt.clock.string(from: $0) } ?? "", mono: true, dot: true)) }
        let caption = ov.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !caption.isEmpty { items.append(Item(position: ov.textPosition, text: caption, mono: false, dot: true)) }
        if ov.watermark { items.append(Item(position: ov.watermarkPosition, text: "rewnd", mono: true, chevrons: true, wordmark: true, small: true)) }
        guard !items.isEmpty else { return }

        let W = size.width, H = size.height
        let base = (min(W, H) * 0.034 * CGFloat(ov.scale.clamped(to: 0.4...3))).rounded()
        let edge = (min(W, H) * 0.035).rounded()
        let gap = (base * 0.35).rounded()
        let accent = cgColor(hex: ov.accent)
        let ink = cgColor(hex: ov.textColor)
        var used: [String: CGFloat] = [:]   // how far each corner's stack has grown

        for item in items {
            let px = item.small ? (base * 0.82).rounded() : base
            let font = Fonts.ctFont(mono: item.mono, size: px)
            let line = makeLine(item, font: font, accent: accent, ink: ink)
            var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
            let tw = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
            let padX = px * 0.62, padY = px * 0.38
            let iconW: CGFloat = item.chevrons ? px * 1.15 : (item.dot ? px * 0.95 : 0)
            let w = (tw + padX * 2 + iconW).rounded(), h = (px + padY * 2).rounded()

            let parts = item.position.split(separator: "-").map(String.init)
            let vert = parts.first ?? "top", horiz = parts.count > 1 ? parts[1] : "left"
            var x: CGFloat
            switch horiz {
            case "left": x = edge
            case "right": x = W - w - edge
            default: x = (W - w) / 2
            }
            x = max(min(x, W - w - edge), min(edge, max(0, (W - w) / 2)))
            let stacked = used[item.position, default: 0]
            used[item.position] = stacked + h + gap
            // y of the pill's top edge, measured from the top of the frame
            let yTop = vert == "top" ? edge + stacked : H - h - edge - stacked

            ctx.saveGState()
            // Work in a top-left, y-down box for this pill, like the Python version.
            ctx.translateBy(x: x, y: H - yTop)
            ctx.scaleBy(x: 1, y: -1)

            let rect = CGRect(x: 0, y: 0, width: w, height: h)
            let radius = min(h, w) / 2
            ctx.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
            ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: CGFloat(ov.pillOpacity.clamped(to: 0...1))))
            ctx.fillPath()

            var tx = padX
            let cy = h / 2
            if item.dot {
                let r = px * 0.22
                ctx.setFillColor(accent)
                ctx.fillEllipse(in: CGRect(x: tx, y: cy - r, width: 2 * r, height: 2 * r))
                tx += iconW
            }
            if item.chevrons {
                let k = px * 1.1 / 24
                ctx.setStrokeColor(accent)
                ctx.setLineWidth(max(2, 2.6 * k))
                ctx.setLineCap(.round)
                ctx.setLineJoin(.round)
                for firstX: CGFloat in [11, 19] {
                    ctx.move(to: CGPoint(x: tx + (firstX - 3) * k, y: cy - 6 * k))
                    ctx.addLine(to: CGPoint(x: tx + (firstX - 9) * k, y: cy))
                    ctx.addLine(to: CGPoint(x: tx + (firstX - 3) * k, y: cy + 6 * k))
                }
                ctx.strokePath()
                tx += iconW
            }

            // CoreText draws y-up; flip the text matrix back inside our y-down box.
            ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
            ctx.textPosition = CGPoint(x: tx, y: cy + (ascent - descent) / 2)
            CTLineDraw(line, ctx)
            ctx.restoreGState()
        }
    }

    private static func makeLine(_ item: Item, font: CTFont, accent: CGColor, ink: CGColor) -> CTLine {
        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        let colorKey = NSAttributedString.Key(kCTForegroundColorAttributeName as String)
        let s = NSMutableAttributedString(string: item.text, attributes: [fontKey: font, colorKey: ink])
        if item.wordmark, item.text.count >= 2 {
            s.addAttribute(colorKey, value: accent, range: NSRange(location: 1, length: 1))
        }
        return CTLineCreateWithAttributedString(s)
    }
}
