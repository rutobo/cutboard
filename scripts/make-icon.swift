// Generates a macOS HIG-compliant AppIcon.iconset from a square master PNG.
// Usage: swift scripts/make-icon.swift <source.png> <output.iconset>
import AppKit
import CoreGraphics

guard CommandLine.arguments.count == 3 else {
    fputs("Usage: swift scripts/make-icon.swift <source.png> <output.iconset>\n", stderr)
    exit(1)
}

let sourceURL = URL(fileURLWithPath: CommandLine.arguments[1])
let outDir = URL(fileURLWithPath: CommandLine.arguments[2])

guard let nsImage = NSImage(contentsOf: sourceURL),
      let cgSource = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    fputs("Failed to load source image at \(sourceURL.path)\n", stderr)
    exit(1)
}

try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

func renderIcon(px: Int) -> Data {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: px,
        pixelsHigh: px,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!

    NSGraphicsContext.saveGraphicsState()
    let nsCtx = NSGraphicsContext(bitmapImageRep: rep)!
    nsCtx.imageInterpolation = .high
    NSGraphicsContext.current = nsCtx
    let ctx = nsCtx.cgContext
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    let s = CGFloat(px) / 1024.0
    ctx.scaleBy(x: s, y: s)

    // macOS HIG icon grid: 824x824 rounded squircle centered in 1024x1024 (r = 185)
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let squircle = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)

    // Subtle macOS Dock elevation shadow
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -12),
        blur: 28,
        color: CGColor(gray: 0, alpha: 0.42)
    )
    ctx.addPath(squircle)
    ctx.setFillColor(CGColor(srgbRed: 0.06, green: 0.07, blue: 0.085, alpha: 1))
    ctx.fillPath()
    ctx.restoreGState()

    // Draw the master artwork clipped cleanly to the squircle, slightly zoomed (1.12x)
    // so the C-mark + golden playhead have bold, balanced visual weight in the Dock.
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()

    let zoom: CGFloat = 1.12
    let drawSize = body.width * zoom
    let drawRect = CGRect(
        x: body.midX - drawSize / 2,
        y: body.midY - drawSize / 2,
        width: drawSize,
        height: drawSize
    )
    ctx.draw(cgSource, in: drawRect)
    ctx.restoreGState()

    // Subtle machined glass top-to-bottom inner rim highlight
    ctx.saveGState()
    let rimInset = body.insetBy(dx: 2, dy: 2)
    let rimPath = CGPath(roundedRect: rimInset, cornerWidth: 183, cornerHeight: 183, transform: nil)
    ctx.addPath(rimPath)
    ctx.setLineWidth(4)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    let rimGrad = CGGradient(
        colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
        colors: [
            CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.24),
            CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.06),
            CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.35),
        ] as CFArray,
        locations: [0.0, 0.45, 1.0]
    )!
    ctx.drawLinearGradient(
        rimGrad,
        start: CGPoint(x: 512, y: body.maxY),
        end: CGPoint(x: 512, y: body.minY),
        options: []
    )
    ctx.restoreGState()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let sizes: [(String, Int)] = [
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

for (name, px) in sizes {
    try renderIcon(px: px).write(to: outDir.appendingPathComponent(name))
}
print("Generated iconset at \(outDir.path)")
