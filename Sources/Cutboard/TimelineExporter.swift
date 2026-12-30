import AppKit
import AVFoundation
import UniformTypeIdentifiers

/// Exports the track attached to a Timeline block to MP4 (H.264 video, AAC audio).
@MainActor
enum TimelineExporter {
    /// Prompt for a destination path, build the composition, and export with a progress sheet.
    static func run(layers: [SequenceBuilder.Layer], fps: Double, name: String, in window: NSWindow) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = "\(safe.isEmpty ? "Timeline" : safe).mp4"
        panel.canCreateDirectories = true
        panel.title = "Export Timeline"
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            MainActor.assumeIsolated { start(layers: layers, fps: fps, to: url, in: window) }
        }
    }

    private static func start(layers: [SequenceBuilder.Layer], fps: Double, to url: URL, in window: NSWindow) {
        Task { @MainActor in
            guard let built = await SequenceBuilder.build(layers, fps: fps) else {
                fail("Failed to build video from clips.", in: window); return
            }
            // The save panel already prompted about overwriting an existing file.
            try? FileManager.default.removeItem(at: url)
            guard let session = AVAssetExportSession(asset: built.asset,
                                                     presetName: AVAssetExportPresetHighestQuality) else {
                fail("Export in this format is unavailable.", in: window); return
            }
            session.outputURL = url
            session.outputFileType = .mp4
            session.videoComposition = built.videoComposition
            session.audioMix = built.audioMix
            session.shouldOptimizeForNetworkUse = true

            // Progress sheet with a Cancel button.
            let alert = NSAlert()
            alert.messageText = "Exporting Timeline…"
            alert.informativeText = url.lastPathComponent
            let bar = NSProgressIndicator(frame: NSRect(x: 0, y: 0, width: 300, height: 20))
            bar.isIndeterminate = false
            bar.minValue = 0
            bar.maxValue = 1
            alert.accessoryView = bar
            alert.addButton(withTitle: "Cancel")
            alert.beginSheetModal(for: window) { response in
                if response == .alertFirstButtonReturn { session.cancelExport() }
            }
            let timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { _ in
                MainActor.assumeIsolated { bar.doubleValue = Double(session.progress) }
            }

            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                session.exportAsynchronously { done.resume() }
            }
            timer.invalidate()
            window.endSheet(alert.window)

            switch session.status {
            case .completed:
                NSWorkspace.shared.activateFileViewerSelecting([url])
            case .cancelled:
                try? FileManager.default.removeItem(at: url)
            default:
                try? FileManager.default.removeItem(at: url)
                fail(session.error?.localizedDescription ?? "Unknown error.", in: window)
            }
        }
    }

    /// Headless export (for MCP): builds the composition and writes MP4 to the specified path.
    static func exportHeadless(layers: [SequenceBuilder.Layer], fps: Double, to url: URL) async -> Result<Double, MCPError> {
        guard let built = await SequenceBuilder.build(layers, fps: fps) else {
            return .failure(.init(message: "Failed to build composition from clips."))
        }
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: url)

        guard let session = AVAssetExportSession(asset: built.asset,
                                                 presetName: AVAssetExportPresetHighestQuality) else {
            return .failure(.init(message: "MP4 export is unavailable."))
        }
        session.outputURL = url
        session.outputFileType = .mp4
        session.videoComposition = built.videoComposition
        session.audioMix = built.audioMix
        session.shouldOptimizeForNetworkUse = true

        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously { done.resume() }
        }

        switch session.status {
        case .completed:
            return .success(built.total)
        case .cancelled:
            try? FileManager.default.removeItem(at: url)
            return .failure(.init(message: "Export cancelled."))
        default:
            try? FileManager.default.removeItem(at: url)
            return .failure(.init(message: session.error?.localizedDescription ?? "Unknown export error."))
        }
    }

    static func fail(_ text: String, in window: NSWindow) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Export Failed"
        alert.informativeText = text
        alert.beginSheetModal(for: window)
    }
}
