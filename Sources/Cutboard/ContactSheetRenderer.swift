import AppKit
import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// Нативный генератор контакт-листов (сеток миниатюр с таймкодами) для ИИ-зрения.
/// Работает полностью через AVFoundation + CoreGraphics (0 внешних зависимостей, без ffmpeg).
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
        frameCount: Int = 6,
        tileWidth: Int = 320,
        columns: Int = 3,
        outputPath: String? = nil
    ) async throws -> Output {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let cmDur = try await asset.load(.duration)
        let fileDuration = cmDur.seconds.isFinite ? cmDur.seconds : 0
        guard fileDuration > 0 else {
            throw MCPError(message: "Не удалось определить длительность видео: \(url.lastPathComponent)")
        }

        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw MCPError(message: "В файле нет видеодорожки: \(url.lastPathComponent)")
        }
        let (natural, transform) = try await videoTrack.load(.naturalSize, .preferredTransform)
        let oriented = CGRect(origin: .zero, size: natural).applying(transform)
        let aspect = max(abs(oriented.width) / max(abs(oriented.height), 1), 0.25)

        let clampedStart = max(0, min(start, max(0, fileDuration - 0.05)))
        let span = max(0.05, min(duration ?? (fileDuration - clampedStart), fileDuration - clampedStart))
        let count = max(1, min(frameCount, 24))
        let cols = max(1, min(columns, count))
        let rows = (count + cols - 1) / cols
        let tw = max(120, min(tileWidth, 640))
        let th = max(68, Int((Double(tw) / Double(aspect)).rounded()))

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: tw * 2, height: th * 2)
        generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 4)
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 4)

        var frames: [(time: Double, image: CGImage)] = []
        for i in 0..<count {
            let t = clampedStart + span * (Double(i) + 0.5) / Double(count)
            let cmTime = CMTime(seconds: t, preferredTimescale: 600)
            if let (img, _) = try? await generator.image(at: cmTime) {
                frames.append((t, img))
            }
        }
        guard !frames.isEmpty else {
            throw MCPError(message: "Не удалось извлечь кадры из видео: \(url.lastPathComponent)")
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
            throw MCPError(message: "Не удалось создать графический контекст для контакт-листа.")
        }

        // Тёмный фон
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
            // В CGContext y растёт вверх — рисуем строки сверху вниз.
            let tileX = CGFloat(col * tw)
            let tileY = CGFloat((rows - 1 - row) * th)
            let tileRect = CGRect(x: tileX, y: tileY, width: CGFloat(tw), height: CGFloat(th))

            // Вписываем кадр с сохранением пропорций.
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

            // Тонкая рамка между плитками.
            ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.6))
            ctx.setLineWidth(1)
            ctx.stroke(tileRect.insetBy(dx: 0.5, dy: 0.5))

            // Плашка с таймкодом в левом нижнем углу плитки.
            let label = formatTimestamp(entry.time)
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
            throw MCPError(message: "Не удалось сформировать изображение контакт-листа.")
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
            throw MCPError(message: "Не удалось создать JPEG-файл: \(destURL.path)")
        }
        let jpegOptions: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.78]
        CGImageDestinationAddImage(dest, sheetImage, jpegOptions as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw MCPError(message: "Не удалось записать JPEG-файл: \(destURL.path)")
        }

        return Output(
            outputPath: destURL.path,
            width: sheetW,
            height: sheetH,
            frameCount: frames.count,
            timestamps: frames.map { ($0.time * 100).rounded() / 100 }
        )
    }

    private static func formatTimestamp(_ seconds: Double) -> String {
        let total = max(0, seconds)
        let m = Int(total) / 60
        let s = total - Double(m * 60)
        return String(format: "%d:%04.1f", m, s)
    }
}
