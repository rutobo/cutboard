import Foundation
import WhisperKit

extension Notification.Name {
    static let whisperModelsDidChange = Notification.Name("CutboardWhisperModelsDidChange")
}

/// Описание доступной CoreML-модели WhisperKit, которую пользователь может скачать.
struct WhisperModelSpec: Equatable, Hashable {
    let id: String
    let title: String
    let sizeLabel: String
    let note: String

    static let all: [WhisperModelSpec] = [
        WhisperModelSpec(
            id: "openai_whisper-tiny",
            title: "Tiny",
            sizeLabel: "~75 МБ",
            note: "Мгновенная, базовое качество"
        ),
        WhisperModelSpec(
            id: "openai_whisper-base",
            title: "Base",
            sizeLabel: "~145 МБ",
            note: "Быстрая, простые диалоги"
        ),
        WhisperModelSpec(
            id: "openai_whisper-small",
            title: "Small",
            sizeLabel: "~465 МБ",
            note: "Хороший баланс скорости и точности"
        ),
        WhisperModelSpec(
            id: "openai_whisper-large-v3-v20240930_turbo_632MB",
            title: "Large v3 Turbo (компактная)",
            sizeLabel: "~632 МБ",
            note: "Рекомендуется: высокая точность и скорость"
        ),
        WhisperModelSpec(
            id: "openai_whisper-large-v3_turbo_954MB",
            title: "Large v3 Turbo (квантованная)",
            sizeLabel: "~954 МБ",
            note: "Высокая точность, меньше памяти"
        ),
        WhisperModelSpec(
            id: "openai_whisper-large-v3-v20240930",
            title: "Large v3 Turbo (FP16)",
            sizeLabel: "~1.5 ГБ",
            note: "Полная неквантованная модель (максимальная точность)"
        ),
    ]

    static let defaultModel = all[3]
}

/// Язык распознавания речи по умолчанию в настройках Whisper.
struct WhisperLanguage: Equatable, Hashable {
    let code: String
    let title: String

    static let all: [WhisperLanguage] = [
        WhisperLanguage(code: "auto", title: "Автоопределение"),
        WhisperLanguage(code: "ru", title: "Русский (ru)"),
        WhisperLanguage(code: "en", title: "English (en)"),
        WhisperLanguage(code: "uk", title: "Українська (uk)"),
        WhisperLanguage(code: "kk", title: "Қазақша (kk)"),
        WhisperLanguage(code: "es", title: "Español (es)"),
        WhisperLanguage(code: "de", title: "Deutsch (de)"),
        WhisperLanguage(code: "fr", title: "Français (fr)"),
        WhisperLanguage(code: "th", title: "ไทย (th)"),
        WhisperLanguage(code: "ja", title: "日本語 (ja)"),
        WhisperLanguage(code: "zh", title: "中文 (zh)"),
    ]

    static let defaultLanguage = all[0]
}

struct TranscriptSegment: Codable {
    let start: Double
    let end: Double
    let text: String
}

struct TranscriptOutput: Codable {
    let model: String
    let language: String
    let text: String
    let segments: [TranscriptSegment]
}

/// Менеджер локальных моделей WhisperKit и нативного движка транскрипции.
/// Веса моделей хранятся вне `Cutboard.app` — в `~/Library/Application Support/Cutboard/Models/`.
@MainActor
final class WhisperModelManager {
    static let shared = WhisperModelManager()

    private let selectedKey = "whisperSelectedModelID"
    private let languageKey = "whisperSelectedLanguage"

    /// Текущая выбранная модель.
    var selectedModelID: String {
        didSet {
            guard selectedModelID != oldValue else { return }
            UserDefaults.standard.set(selectedModelID, forKey: selectedKey)
            if loadedModelID != selectedModelID {
                loadedPipe = nil
                loadedModelID = nil
            }
            NotificationCenter.default.post(name: .whisperModelsDidChange, object: self)
        }
    }

    /// Язык по умолчанию (`"auto"` или ISO-код вроде `"ru"`, `"en"`).
    var selectedLanguageCode: String {
        didSet {
            guard selectedLanguageCode != oldValue else { return }
            UserDefaults.standard.set(selectedLanguageCode, forKey: languageKey)
            NotificationCenter.default.post(name: .whisperModelsDidChange, object: self)
        }
    }

    private(set) var downloadingModelID: String?
    private(set) var downloadProgress: Double = 0
    private(set) var lastError: String?

    private var loadedPipe: WhisperKit?
    private var loadedModelID: String?

    var modelsBaseURL: URL {
        let appSupport = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Cutboard/Models", isDirectory: true)
        if !FileManager.default.fileExists(atPath: appSupport.path) {
            try? FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        }
        return appSupport
    }

    private init() {
        let saved = UserDefaults.standard.string(forKey: selectedKey)
        if let saved, WhisperModelSpec.all.contains(where: { $0.id == saved }) {
            selectedModelID = saved
        } else {
            selectedModelID = WhisperModelSpec.defaultModel.id
        }
        let savedLang = UserDefaults.standard.string(forKey: languageKey)
        if let savedLang, WhisperLanguage.all.contains(where: { $0.code == savedLang }) {
            selectedLanguageCode = savedLang
        } else {
            selectedLanguageCode = WhisperLanguage.defaultLanguage.code
        }
    }

    var selectedSpec: WhisperModelSpec {
        WhisperModelSpec.all.first(where: { $0.id == selectedModelID }) ?? .defaultModel
    }

    var selectedLanguage: WhisperLanguage {
        WhisperLanguage.all.first(where: { $0.code == selectedLanguageCode }) ?? .defaultLanguage
    }

    /// Папка скачанной модели (если есть на диске и содержит AudioEncoder.mlmodelc).
    func localFolder(for modelID: String) -> URL? {
        let direct = modelsBaseURL
            .appendingPathComponent("models/argmaxinc/whisperkit-coreml", isDirectory: true)
            .appendingPathComponent(modelID, isDirectory: true)
        if hasModelFiles(at: direct) { return direct }

        // На случай, если HubApi сложил под другим подкаталогом внутри modelsBaseURL.
        let fm = FileManager.default
        if let enumerator = fm.enumerator(
            at: modelsBaseURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let url as URL in enumerator {
                if url.lastPathComponent == modelID, hasModelFiles(at: url) {
                    return url
                }
            }
        }
        return nil
    }

    private func hasModelFiles(at folder: URL) -> Bool {
        let encoder = folder.appendingPathComponent("AudioEncoder.mlmodelc").path
        let decoder = folder.appendingPathComponent("TextDecoder.mlmodelc").path
        return FileManager.default.fileExists(atPath: encoder)
            && FileManager.default.fileExists(atPath: decoder)
    }

    func isDownloaded(_ modelID: String) -> Bool {
        localFolder(for: modelID) != nil
    }

    /// Скачать выбранную модель с прогрессом (0...1).
    func download(modelID: String, onProgress: ((Double) -> Void)? = nil) async throws -> URL {
        guard downloadingModelID == nil else {
            throw MCPError(message: "Уже идёт скачивание модели \(downloadingModelID ?? "").")
        }
        downloadingModelID = modelID
        downloadProgress = 0
        lastError = nil
        NotificationCenter.default.post(name: .whisperModelsDidChange, object: self)

        defer {
            downloadingModelID = nil
            downloadProgress = 0
            NotificationCenter.default.post(name: .whisperModelsDidChange, object: self)
        }

        do {
            let base = modelsBaseURL
            let folder = try await WhisperKit.download(
                variant: modelID,
                downloadBase: base,
                progressCallback: { progress in
                    let frac = progress.fractionCompleted
                    Task { @MainActor in
                        WhisperModelManager.shared.downloadProgress = frac
                        onProgress?(frac)
                        NotificationCenter.default.post(name: .whisperModelsDidChange, object: WhisperModelManager.shared)
                    }
                }
            )
            return folder
        } catch {
            lastError = error.localizedDescription
            throw error
        }
    }

    /// Удалить скачанную модель с диска.
    func deleteModel(_ modelID: String) throws {
        guard let folder = localFolder(for: modelID) else { return }
        if loadedModelID == modelID {
            loadedPipe = nil
            loadedModelID = nil
        }
        try FileManager.default.removeItem(at: folder)
        NotificationCenter.default.post(name: .whisperModelsDidChange, object: self)
    }

    /// Транскрибировать медиафайл (или его отрезок `[start, start+duration]`) локальной моделью WhisperKit.
    func transcribe(
        url: URL,
        start: Double? = nil,
        duration: Double? = nil,
        language: String? = nil,
        modelID: String? = nil,
        autoDownload: Bool = false
    ) async throws -> TranscriptOutput {
        let targetID = modelID ?? selectedModelID
        let folder: URL
        if let existing = localFolder(for: targetID) {
            folder = existing
        } else if autoDownload {
            folder = try await download(modelID: targetID)
        } else {
            throw MCPError(
                message: "Модель Whisper '\(targetID)' ещё не скачана. Откройте Настройки (⌘,) в Cutboard и скачайте модель, либо вызовите download_whisper_model."
            )
        }

        let pipe: WhisperKit
        if let existing = loadedPipe, loadedModelID == targetID {
            pipe = existing
        } else {
            let config = WhisperKitConfig(
                modelFolder: folder.path,
                verbose: false,
                logLevel: .error,
                prewarm: false,
                load: true,
                download: false
            )
            let created = try await WhisperKit(config)
            loadedPipe = created
            loadedModelID = targetID
            pipe = created
        }

        var clipTimestamps: [Float] = []
        if let s = start {
            clipTimestamps.append(Float(max(0, s)))
            if let d = duration, d > 0 {
                clipTimestamps.append(Float(max(0, s + d)))
            }
        }

        let rawLang = (language?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? selectedLanguageCode
        let explicitLang = (rawLang != "auto") ? rawLang : nil

        let options = DecodingOptions(
            verbose: false,
            task: .transcribe,
            language: explicitLang,
            temperature: 0.0,
            temperatureIncrementOnFallback: 0.1,
            temperatureFallbackCount: 2,
            topK: 3,
            detectLanguage: explicitLang == nil,
            skipSpecialTokens: true,
            withoutTimestamps: false,
            clipTimestamps: clipTimestamps,
            noSpeechThreshold: 0.6
        )

        let results: [TranscriptionResult] = try await pipe.transcribe(audioPath: url.path, decodeOptions: options)
        let detectedLang = results.first?.language ?? explicitLang ?? "unknown"

        let tokenRegex = try? NSRegularExpression(pattern: #"<\|[^|]+\|>"#)
        // Типичные «галлюцинации» Whisper на тишине и фоновом шуме (артефакты обучающих YouTube/кино-субтитров).
        let hallucinationRegex = try? NSRegularExpression(
            pattern: #"(субтитр|субт[а-яё]+|субрик[а-яё]*|редактор\s+субтитр|продолжение\s+следует|спасибо\s+за\s+просмотр|dimatorzok|amara\.org|subtitles\s+by|thank\s+you\s+for\s+watching|^\W*$)"#,
            options: [.caseInsensitive]
        )
        func clean(_ text: String) -> String {
            var s = text
            if let tokenRegex {
                s = tokenRegex.stringByReplacingMatches(
                    in: s, range: NSRange(s.startIndex..., in: s), withTemplate: ""
                )
            }
            return s.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        var segments: [TranscriptSegment] = []
        for res in results {
            for seg in res.segments {
                // В WhisperKit `noSpeechProb` считается на всё 30-секундное окно, поэтому не отсекаем
                // тихие реплики по нему — убираем только зацикливание и фантомные титры-галлюцинации.
                if seg.compressionRatio >= 2.4 {
                    continue
                }
                let txt = clean(seg.text)
                guard !txt.isEmpty else { continue }
                if let hallucinationRegex,
                   hallucinationRegex.firstMatch(in: txt, range: NSRange(txt.startIndex..., in: txt)) != nil {
                    continue
                }
                segments.append(TranscriptSegment(
                    start: (Double(seg.start) * 100).rounded() / 100,
                    end: (Double(seg.end) * 100).rounded() / 100,
                    text: txt
                ))
            }
        }

        let fullText = segments.map(\.text).joined(separator: " ")
        return TranscriptOutput(model: targetID, language: detectedLang, text: fullText, segments: segments)
    }
}
