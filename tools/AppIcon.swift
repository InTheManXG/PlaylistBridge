import AppKit
import Foundation

@main
struct AppIcon {
    private enum IconError: Error { case invalidDirectory, bitmap, png }

    static func main() throws {
        guard CommandLine.arguments.count == 2 else { throw IconError.invalidDirectory }
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        guard directory.pathExtension == "iconset" else { throw IconError.invalidDirectory }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // 同一像素尺寸在 iconset 中可能对应不同点数，分别写入标准和 Retina 资源。
        for size in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let suffix = scale == 2 ? "@2x" : ""
                let name = "icon_\(size)x\(size)\(suffix).png"
                let png = try render(pixels: size * scale)
                try png.write(to: directory.appendingPathComponent(name), options: .atomic)
            }
        }
    }

    private static func render(pixels: Int) throws -> Data {
        guard let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                           isPlanar: false, colorSpaceName: .deviceRGB,
                                           bytesPerRow: 0, bitsPerPixel: 0),
              let graphics = NSGraphicsContext(bitmapImageRep: image) else { throw IconError.bitmap }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = graphics
        let context = graphics.cgContext
        let scale = CGFloat(pixels) / 1024
        context.scaleBy(x: scale, y: scale)
        context.clear(CGRect(x: 0, y: 0, width: 1024, height: 1024))

        // 在系统图标的透明留白内，四个角用相切曲线向直边平滑过渡。
        let base = NSBezierPath()
        base.move(to: NSPoint(x: 368, y: 100))
        base.line(to: NSPoint(x: 656, y: 100))
        base.curve(to: NSPoint(x: 924, y: 368), controlPoint1: NSPoint(x: 852, y: 100), controlPoint2: NSPoint(x: 924, y: 172))
        base.line(to: NSPoint(x: 924, y: 656))
        base.curve(to: NSPoint(x: 656, y: 924), controlPoint1: NSPoint(x: 924, y: 852), controlPoint2: NSPoint(x: 852, y: 924))
        base.line(to: NSPoint(x: 368, y: 924))
        base.curve(to: NSPoint(x: 100, y: 656), controlPoint1: NSPoint(x: 172, y: 924), controlPoint2: NSPoint(x: 100, y: 852))
        base.line(to: NSPoint(x: 100, y: 368))
        base.curve(to: NSPoint(x: 368, y: 100), controlPoint1: NSPoint(x: 100, y: 172), controlPoint2: NSPoint(x: 172, y: 100))
        base.close()
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -15 * scale), blur: 24 * scale,
                          color: NSColor.black.withAlphaComponent(0.26).cgColor)
        NSColor.black.setFill()
        base.fill()
        context.restoreGState()
        NSGradient(colors: [color(0x179889), color(0x08635F), color(0x042E3D)])?.draw(in: base, angle: -65)
        if pixels >= 128 {
            base.lineWidth = 4
            NSColor.white.withAlphaComponent(0.22).setStroke()
            base.stroke()
        }

        // 两个音符共用一道桥拱。采用单条闭合轮廓，避免符头与符干相接处出现细缝。
        let note = NSBezierPath()
        note.move(to: NSPoint(x: 318, y: 392))
        note.line(to: NSPoint(x: 318, y: 561))
        note.curve(to: NSPoint(x: 558, y: 788), controlPoint1: NSPoint(x: 318, y: 697), controlPoint2: NSPoint(x: 421, y: 788))
        note.curve(to: NSPoint(x: 798, y: 561), controlPoint1: NSPoint(x: 695, y: 788), controlPoint2: NSPoint(x: 798, y: 697))
        note.line(to: NSPoint(x: 798, y: 371))
        note.curve(to: NSPoint(x: 672, y: 257), controlPoint1: NSPoint(x: 798, y: 301), controlPoint2: NSPoint(x: 737, y: 257))
        note.curve(to: NSPoint(x: 588, y: 327), controlPoint1: NSPoint(x: 619, y: 257), controlPoint2: NSPoint(x: 588, y: 286))
        note.curve(to: NSPoint(x: 706, y: 411), controlPoint1: NSPoint(x: 588, y: 375), controlPoint2: NSPoint(x: 638, y: 402))
        note.line(to: NSPoint(x: 706, y: 556))
        note.curve(to: NSPoint(x: 558, y: 683), controlPoint1: NSPoint(x: 706, y: 635), controlPoint2: NSPoint(x: 642, y: 683))
        note.curve(to: NSPoint(x: 410, y: 556), controlPoint1: NSPoint(x: 474, y: 683), controlPoint2: NSPoint(x: 410, y: 635))
        note.line(to: NSPoint(x: 410, y: 352))
        note.curve(to: NSPoint(x: 284, y: 238), controlPoint1: NSPoint(x: 410, y: 282), controlPoint2: NSPoint(x: 349, y: 238))
        note.curve(to: NSPoint(x: 200, y: 308), controlPoint1: NSPoint(x: 231, y: 238), controlPoint2: NSPoint(x: 200, y: 267))
        note.curve(to: NSPoint(x: 318, y: 392), controlPoint1: NSPoint(x: 200, y: 356), controlPoint2: NSPoint(x: 250, y: 383))
        note.close()
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -10 * scale), blur: 14 * scale,
                          color: NSColor.black.withAlphaComponent(0.24).cgColor)
        color(0xE4D7C0).setFill()
        note.fill()
        context.restoreGState()
        NSGradient(starting: color(0xFFFFF7), ending: color(0xFFEDCD))?.draw(in: note, angle: -85)

        // 缩至 Finder 列表尺寸时增加波形宽度，减少细线被抗锯齿吞掉的情况。
        let width: CGFloat = pixels <= 32 ? 50 : 41
        let wave = NSBezierPath()
        for (center, height) in [(CGFloat(478), CGFloat(106)), (558, 224), (638, 106)] {
            let bar = NSRect(x: center - width / 2, y: 510 - height / 2, width: width, height: height)
            wave.appendRoundedRect(bar, xRadius: width / 2, yRadius: width / 2)
        }
        NSGradient(starting: color(0xFFCD73), ending: color(0xFF8247))?.draw(in: wave, angle: -90)
        guard let data = image.representation(using: .png, properties: [:]) else { throw IconError.png }
        return data
    }

    private static func color(_ rgb: Int) -> NSColor {
        NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }
}
