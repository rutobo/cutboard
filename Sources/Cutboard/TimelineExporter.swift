import AppKit
import AVFoundation
import UniformTypeIdentifiers

/// Экспорт дорожки, прикреплённой к блоку Timeline, в mp4 (H.264, звук AAC).
@MainActor
enum TimelineExporter {
    /// Спросить, куда сохранить, собрать композицию и экспортировать с окном прогресса.
    static func run(layers: [SequenceBuilder.Layer], fps: Double, name: String, in window: NSWindow) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = "\(safe.isEmpty ? "Timeline" : safe).mp4"
        panel.canCreateDirectories = true
        panel.title = "Экспорт timeline"
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            MainActor.assumeIsolated { start(layers: layers, fps: fps, to: url, in: window) }
        }
    }

    private static func start(layers: [SequenceBuilder.Layer], fps: Double, to url: URL, in window: NSWindow) {
        Task { @MainActor in
            guard let built = await SequenceBuilder.build(layers, fps: fps) else {
                fail("Не удалось собрать видео из клипов.", in: window); return
            }
            // Панель сохранения уже спросила про замену файла.
            try? FileManager.default.removeItem(at: url)
            guard let session = AVAssetExportSession(asset: built.asset,
                                                     presetName: AVAssetExportPresetHighestQuality) else {
                fail("Экспорт в этом формате недоступен.", in: window); return
            }
            session.outputURL = url
            session.outputFileType = .mp4
            session.videoComposition = built.videoComposition
            session.shouldOptimizeForNetworkUse = true

            // Окно прогресса с кнопкой «Отмена».
            let alert = NSAlert()
            alert.messageText = "Экспорт timeline…"
            alert.informativeText = url.lastPathComponent
            let bar = NSProgressIndicator(frame: NSRect(x: 0, y: 0, width: 300, height: 20))
            bar.isIndeterminate = false
            bar.minValue = 0
            bar.maxValue = 1
            alert.accessoryView = bar
            alert.addButton(withTitle: "Отмена")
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
                fail(session.error?.localizedDescription ?? "Неизвестная ошибка.", in: window)
            }
        }
    }

    /// Безголовый экспорт (для MCP): собирает композицию и сохраняет mp4 по указанному пути.
    static func exportHeadless(layers: [SequenceBuilder.Layer], fps: Double, to url: URL) async -> Result<Double, MCPError> {
        guard let built = await SequenceBuilder.build(layers, fps: fps) else {
            return .failure(.init(message: "Не удалось собрать композицию из клипов."))
        }
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: url)

        guard let session = AVAssetExportSession(asset: built.asset,
                                                 presetName: AVAssetExportPresetHighestQuality) else {
            return .failure(.init(message: "Экспорт в MP4 недоступен."))
        }
        session.outputURL = url
        session.outputFileType = .mp4
        session.videoComposition = built.videoComposition
        session.shouldOptimizeForNetworkUse = true

        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously { done.resume() }
        }

        switch session.status {
        case .completed:
            return .success(built.total)
        case .cancelled:
            try? FileManager.default.removeItem(at: url)
            return .failure(.init(message: "Экспорт отменён."))
        default:
            try? FileManager.default.removeItem(at: url)
            return .failure(.init(message: session.error?.localizedDescription ?? "Неизвестная ошибка экспорта."))
        }
    }

    static func fail(_ text: String, in window: NSWindow) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Экспорт не удался"
        alert.informativeText = text
        alert.beginSheetModal(for: window)
    }
}
