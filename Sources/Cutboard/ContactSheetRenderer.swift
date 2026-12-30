import AppKit
import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// Native contact-sheet generator (thumbnail grids with burned-in timestamps) for AI vision.
/// Runs entirely on AVFoundation + CoreGraphics (zero external dependencies, no ffmpeg).
enum ContactSheetRenderer {
    struct Output {
        let outputPath: String
        let width: Int
        let height: Int
        let frameCount: Int
        let timestamps: [Double]
    }

    static func render(
        url: URL,
        start: Double = 0,
        duration: Double? = nil,
        timestamps: [Double]? = nil,
        frameCount: Int = 6,
        tileWidth: Int = 320,
        columns: Int = 3,
        outputPath: String? = nil
    ) async throws -> Output {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let cmDur = try await asset.load(.duration)
        let fileDuration = cmDur.seconds.isFinite ? cmDur.seconds : 0
        guard fileDuration > 0 else {
            throw MCPError(message: "Could not determine video duration: \(url.lastPathComponent)")
        }

        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw MCPError(message: "No video track found in file: \(url.lastPathComponent)")
        }
        let (natural, transform) = try await videoTrack.load(.naturalSize, .preferredTransform)
        let oriented = CGRect(origin: .zero, size: natural).applying(transform)
        let aspect = max(abs(oriented.width) / max(abs(oriented.height), 1), 0.25)

        let sampleTimes: [Double]
        let useExactSeek: Bool
        let maxTime = max(0, fileDuration - 0.001)

        if let explicitTimestamps = timestamps, !explicitTimestamps.isEmpty {
            let clamped = explicitTimestamps
                .filter(\.isFinite)
                .prefix(24)
                .map { max(0, min($0, maxTime)) }
            guard !clamped.isEmpty else {
                throw MCPError(message: "No valid finite timestamps provided.")
            }
            sampleTimes = Array(clamped)
            useExactSeek = true
        } else {
            let clampedStart = max(0, min(start, max(0, fileDuration - 0.05)))
            let span = max(0.05, min(duration ?? (fileDuration - clampedStart), fileDuration - clampedStart))
            let count = max(1, min(frameCount, 24))
            sampleTimes = (0..<count).map { i in
                clampedStart + span * (Double(i) + 0.5) / Double(count)
            }
            useExactSeek = span <= 10.0
        }

        let cols = max(1, min(columns, sampleTimes.count))
        let rows = (sampleTimes.count + cols - 1) / cols
        let tw = max(120, min(tileWidth, 640))
        let th = max(68, Int((Double(tw) / Double(aspect)).rounded()))

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: tw * 2, height: th * 2)
        if useExactSeek {
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
        } else {
            generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 4)
            generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 4)
        }

        var frames: [(time: Double, image: CGImage)] = []
        for t in sampleTimes {
            let cmTime = CMTime(seconds: t, preferredTimescale: 600)
            if let (img, actualTime) = try? await generator.image(at: cmTime) {
                let recorded = (useExactSeek && actualTime.seconds.isFinite) ? actualTime.seconds : t
                frames.append((recorded, img))
            }
        }
        guard !frames.isEmpty else {
            throw MCPError(message: "Failed to extract frames from video: \(url.lastPathComponent)")
        }

        let sheetW = cols * tw
        let sheetH = rows * th
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: sheetW,
            height: sheetH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw MCPError(message: "Failed to create graphics context for contact sheet.")
        }

        // Dark background
        ctx.setFillColor(CGColor(gray: 0.08, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: sheetW, height: sheetH))

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx

        let font = NSFont.monospacedDigitSystemFont(ofSize: max(11, CGFloat(tw) * 0.042), weight: .semibold)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white,
        ]

        for (idx, entry) in frames.enumerated() {
            let col = idx % cols
            let row = idx / cols
            // In CGContext, y grows upward — draw rows from top to bottom.
            let tileX = CGFloat(col * tw)
            let tileY = CGFloat((rows - 1 - row) * th)
            let tileRect = CGRect(x: tileX, y: tileY, width: CGFloat(tw), height: CGFloat(th))

            // Fit frame while preserving aspect ratio.
            let iw = CGFloat(entry.image.width)
            let ih = CGFloat(entry.image.height)
            let scale = min(tileRect.width / max(iw, 1), tileRect.height / max(ih, 1))
            let drawW = iw * scale
            let drawH = ih * scale
            let drawRect = CGRect(
                x: tileRect.minX + (tileRect.width - drawW) / 2,
                y: tileRect.minY + (tileRect.height - drawH) / 2,
                width: drawW,
                height: drawH
            )
            ctx.draw(entry.image, in: drawRect)

            // Thin border between tiles.
            ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.6))
            ctx.setLineWidth(1)
            ctx.stroke(tileRect.insetBy(dx: 0.5, dy: 0.5))

            // Timestamp badge in the bottom-left corner of the tile.
            let label = formatTimestamp(entry.time, precise: useExactSeek)
            let textSize = (label as NSString).size(withAttributes: attrs)
            let badgeRect = CGRect(
                x: tileRect.minX + 6,
                y: tileRect.minY + 6,
                width: textSize.width + 10,
                height: textSize.height + 4
            )
            ctx.setFillColor(CGColor(gray: 0, alpha: 0.68))
            let path = CGPath(roundedRect: badgeRect, cornerWidth: 4, cornerHeight: 4, transform: nil)
            ctx.addPath(path)
            ctx.fillPath()
            (label as NSString).draw(at: NSPoint(x: badgeRect.minX + 5, y: badgeRect.minY + 2), withAttributes: attrs)
        }

        NSGraphicsContext.restoreGraphicsState()

        guard let sheetImage = ctx.makeImage() else {
            throw MCPError(message: "Failed to render contact sheet image.")
        }

        let destURL: URL
        if let outputPath, !outputPath.isEmpty {
            destURL = URL(fileURLWithPath: outputPath)
            try? FileManager.default.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        } else {
            let dir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Cutboard/Previews", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let stem = url.deletingPathExtension().lastPathComponent
            let suffix = UUID().uuidString.prefix(6)
            destURL = dir.appendingPathComponent("\(stem)_sheet_\(suffix).jpg")
        }

        guard let dest = CGImageDestinationCreateWithURL(destURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw MCPError(message: "Failed to create JPEG file: \(destURL.path)")
        }
        let jpegOptions: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.78]
        CGImageDestinationAddImage(dest, sheetImage, jpegOptions as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw MCPError(message: "Failed to write JPEG file: \(destURL.path)")
        }

        return Output(
            outputPath: destURL.path,
            width: sheetW,
            height: sheetH,
            frameCount: frames.count,
            timestamps: frames.map { ($0.time * 1000).rounded() / 1000 }
        )
    }

    private static func formatTimestamp(_ seconds: Double, precise: Bool) -> String {
        let total = max(0, seconds)
        let rounded = precise ? (total * 100).rounded() / 100 : (total * 10).rounded() / 10
        let m = Int(rounded) / 60
        let s = rounded - Double(m * 60)
        return precise ? String(format: "%d:%05.2f", m, s) : String(format: "%d:%04.1f", m, s)
    }
}
