import AppKit
import Foundation

enum IconsetRenderError: Error, CustomStringConvertible {
    case unreadableSVG(String)
    case failedToCreateBitmap(Int)
    case failedToEncodePNG(String)

    var description: String {
        switch self {
        case .unreadableSVG(let path):
            return "unreadable-svg: \(path)"
        case .failedToCreateBitmap(let pixels):
            return "failed-to-create-bitmap: \(pixels)"
        case .failedToEncodePNG(let name):
            return "failed-to-encode-png: \(name)"
        }
    }
}

/// Renders standard macOS `.iconset` PNGs directly via AppKit offscreen bitmap contexts
/// without initializing `NSApplication` or requiring a WindowServer connection.
enum IconsetRenderer {
    private static let entries: [(filename: String, pixels: Int)] = [
        ("icon_16x16.png", 16),
        ("icon_16x16@2x.png", 32),
        ("icon_32x32.png", 32),
        ("icon_32x32@2x.png", 64),
        ("icon_128x128.png", 128),
        ("icon_128x128@2x.png", 256),
        ("icon_256x256.png", 256),
        ("icon_256x256@2x.png", 512),
        ("icon_512x512.png", 512),
        ("icon_512x512@2x.png", 1024),
    ]

    static func render(svgPath: String, outputDir: String) throws {
        guard let image = NSImage(contentsOfFile: svgPath) else {
            throw IconsetRenderError.unreadableSVG(svgPath)
        }
        try FileManager.default.createDirectory(
            atPath: outputDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755]
        )

        for entry in entries {
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: entry.pixels,
                pixelsHigh: entry.pixels,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ) else {
                throw IconsetRenderError.failedToCreateBitmap(entry.pixels)
            }
            rep.size = NSSize(width: entry.pixels, height: entry.pixels)

            guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else {
                throw IconsetRenderError.failedToCreateBitmap(entry.pixels)
            }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            ctx.imageInterpolation = .high
            NSColor.clear.setFill()
            NSRect(x: 0, y: 0, width: entry.pixels, height: entry.pixels).fill()
            // Scale icon.svg (whose squircle occupies 60/64 of the viewBox) so the
            // rendered squircle matches macOS HIG's 824x824 body inside a 1024x1024 canvas.
            let drawScale: CGFloat = 824.0 / 960.0
            let drawSide = CGFloat(entry.pixels) * drawScale
            let drawOrigin = (CGFloat(entry.pixels) - drawSide) * 0.5
            image.draw(
                in: NSRect(x: drawOrigin, y: drawOrigin, width: drawSide, height: drawSide),
                from: .zero,
                operation: .sourceOver,
                fraction: 1.0
            )
            NSGraphicsContext.restoreGraphicsState()

            guard let png = rep.representation(using: .png, properties: [:]) else {
                throw IconsetRenderError.failedToEncodePNG(entry.filename)
            }
            let outPath = (outputDir as NSString).appendingPathComponent(entry.filename)
            try png.write(to: URL(fileURLWithPath: outPath), options: .atomic)
        }
    }
}
