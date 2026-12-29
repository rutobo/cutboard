import Foundation

/// Частота кадров проекта (всего канваса).
struct FrameRate: Hashable {
    let fps: Double
    let title: String

    static let all: [FrameRate] = [
        FrameRate(fps: 24000.0 / 1001.0, title: "23.976"),
        FrameRate(fps: 24, title: "24"),
        FrameRate(fps: 25, title: "25"),
        FrameRate(fps: 30000.0 / 1001.0, title: "29.97"),
        FrameRate(fps: 30, title: "30"),
        FrameRate(fps: 50, title: "50"),
        FrameRate(fps: 60000.0 / 1001.0, title: "59.94"),
        FrameRate(fps: 60, title: "60"),
    ]
    static let standard = FrameRate(fps: 30, title: "30")

    /// Номинальное число кадров в секунде таймкода (29.97 → 30, non-drop-frame).
    var nominal: Int { Int(fps.rounded()) }

    /// Номер кадра, в котором находится время `t` (эпсилон гасит ошибки округления).
    func frameIndex(_ t: Double) -> Int { Int((max(t, 0) * fps + 1e-3).rounded(.down)) }

    /// Начало кадра, содержащего `t`.
    func quantize(_ t: Double) -> Double { Double(frameIndex(t)) / fps }

    /// Таймкод `M:SS:FF` или `H:MM:SS:FF`.
    func timecode(_ t: Double) -> String {
        let f = frameIndex(t), n = nominal
        let total = f / n, ff = f % n
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d:%02d", h, m, s, ff)
                     : String(format: "%d:%02d:%02d", m, s, ff)
    }
}

extension Notification.Name {
    static let frameRateDidChange = Notification.Name("CutboardFrameRateDidChange")
    static let clipNamesVisibilityDidChange = Notification.Name("CutboardClipNamesVisibilityDidChange")
    static let subtitlesVisibilityDidChange = Notification.Name("CutboardSubtitlesVisibilityDidChange")
}

/// Настройки проекта. Пока проект один — синглтон, значение хранится в UserDefaults.
@MainActor
final class ProjectSettings {
    static let shared = ProjectSettings()

    private let key = "projectFrameRate"

    var frameRate: FrameRate {
        didSet {
            guard frameRate != oldValue else { return }
            UserDefaults.standard.set(frameRate.title, forKey: key)
            NotificationCenter.default.post(name: .frameRateDidChange, object: self)
        }
    }

    private let hideNamesKey = "hideClipNames"

    /// Скрыть имена файлов под клипами. По умолчанию имена скрыты.
    var hideClipNames: Bool {
        didSet {
            guard hideClipNames != oldValue else { return }
            UserDefaults.standard.set(hideClipNames, forKey: hideNamesKey)
            NotificationCenter.default.post(name: .clipNamesVisibilityDidChange, object: self)
        }
    }

    private let showSubtitlesKey = "showSubtitles"

    /// Показывать субтитры поверх видео после транскрипции. По умолчанию включены.
    var showSubtitles: Bool {
        didSet {
            guard showSubtitles != oldValue else { return }
            UserDefaults.standard.set(showSubtitles, forKey: showSubtitlesKey)
            NotificationCenter.default.post(name: .subtitlesVisibilityDidChange, object: self)
        }
    }

    private init() {
        hideClipNames = UserDefaults.standard.object(forKey: hideNamesKey) as? Bool ?? true
        showSubtitles = UserDefaults.standard.object(forKey: showSubtitlesKey) as? Bool ?? true
        let saved = UserDefaults.standard.string(forKey: key)
        frameRate = FrameRate.all.first { $0.title == saved } ?? .standard
    }
}
