import Foundation
import WhisperKit

extension Notification.Name {
    static let whisperModelsDidChange = Notification.Name("CutboardWhisperModelsDidChange")
}

/// Description of an available CoreML WhisperKit model that the user can download.
struct WhisperModelSpec: Equatable, Hashable {
    let id: String
    let title: String
    let sizeLabel: String
    let note: String

    static let all: [WhisperModelSpec] = [
        WhisperModelSpec(
            id: "openai_whisper-tiny",
            title: "Tiny",
            sizeLabel: "~75 MB",
            note: "Instant, basic quality"
        ),
        WhisperModelSpec(
            id: "openai_whisper-base",
            title: "Base",
            sizeLabel: "~145 MB",
            note: "Fast, simple dialogue"
        ),
        WhisperModelSpec(
            id: "openai_whisper-small",
            title: "Small",
            sizeLabel: "~465 MB",
            note: "Good balance of speed and accuracy"
        ),
        WhisperModelSpec(
            id: "openai_whisper-large-v3-v20240930_turbo_632MB",
            title: "Large v3 Turbo (compact)",
            sizeLabel: "~632 MB",
            note: "Recommended: high accuracy and speed"
        ),
        WhisperModelSpec(
            id: "openai_whisper-large-v3_turbo_954MB",
            title: "Large v3 Turbo (quantized)",
            sizeLabel: "~954 MB",
            note: "High accuracy, lower memory usage"
        ),
        WhisperModelSpec(
            id: "openai_whisper-large-v3-v20240930",
            title: "Large v3 Turbo (FP16)",
            sizeLabel: "~1.5 GB",
            note: "Full unquantized model (maximum accuracy)"
        ),
    ]

    static let defaultModel = all[3]
}

/// Default speech recognition language in Whisper settings.
struct WhisperLanguage: Equatable, Hashable {
    let code: String
    let title: String

    static let all: [WhisperLanguage] = [
        WhisperLanguage(code: "auto", title: "Auto-detect"),
        WhisperLanguage(code: "ru", title: "Russian (ru)"),
        WhisperLanguage(code: "en", title: "English (en)"),
        WhisperLanguage(code: "uk", title: "Ukrainian (uk)"),
        WhisperLanguage(code: "kk", title: "Kazakh (kk)"),
        WhisperLanguage(code: "es", title: "Spanish (es)"),
        WhisperLanguage(code: "de", title: "German (de)"),
        WhisperLanguage(code: "fr", title: "French (fr)"),
        WhisperLanguage(code: "th", title: "Thai (th)"),
        WhisperLanguage(code: "ja", title: "Japanese (ja)"),
        WhisperLanguage(code: "zh", title: "Chinese (zh)"),
    ]

    static let defaultLanguage = all[0]
}

struct TranscriptWord: Codable, Equatable {
    let word: String
    let start: Double
    let end: Double
    let probability: Double?
}

struct TranscriptSegment: Codable {
    let start: Double
    let end: Double
    let text: String
    let words: [TranscriptWord]?

    init(start: Double, end: Double, text: String, words: [TranscriptWord]? = nil) {
        self.start = start
        self.end = end
        self.text = text
        self.words = words
    }
}

struct TranscriptOutput: Codable {
    let model: String
    let language: String
    let text: String
    let segments: [TranscriptSegment]
}

/// Manager for local WhisperKit models and the native transcription engine.
/// Model weights are stored outside `Cutboard.app` in `~/Library/Application Support/Cutboard/Models/`.
@MainActor
final class WhisperModelManager {
    static let shared = WhisperModelManager()

    private let selectedKey = "whisperSelectedModelID"
    private let languageKey = "whisperSelectedLanguage"

    /// Currently selected model.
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

    /// Default language (`"auto"` or an ISO code such as `"ru"`, `"en"`).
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

    /// Local folder of a downloaded model (if present on disk and containing AudioEncoder.mlmodelc).
    func localFolder(for modelID: String) -> URL? {
        let direct = modelsBaseURL
            .appendingPathComponent("models/argmaxinc/whisperkit-coreml", isDirectory: true)
            .appendingPathComponent(modelID, isDirectory: true)
        if hasModelFiles(at: direct) { return direct }

        // In case HubApi stored the model under a different subdirectory inside modelsBaseURL.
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

    /// Download the selected model with progress reporting (0...1).
    func download(modelID: String, onProgress: ((Double) -> Void)? = nil) async throws -> URL {
        guard downloadingModelID == nil else {
            throw MCPError(message: "Model \(downloadingModelID ?? "") is already downloading.")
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

    /// Delete a downloaded model from disk.
    func deleteModel(_ modelID: String) throws {
        guard let folder = localFolder(for: modelID) else { return }
        if loadedModelID == modelID {
            loadedPipe = nil
            loadedModelID = nil
        }
        try FileManager.default.removeItem(at: folder)
        NotificationCenter.default.post(name: .whisperModelsDidChange, object: self)
    }

    /// Transcribe a media file (or its `[start, start+duration]` segment) using a local WhisperKit model.
    func transcribe(
        url: URL,
        start: Double? = nil,
        duration: Double? = nil,
        language: String? = nil,
        modelID: String? = nil,
        autoDownload: Bool = false,
        wordTimestamps: Bool = true
    ) async throws -> TranscriptOutput {
        let targetID = modelID ?? selectedModelID
        let folder: URL
        if let existing = localFolder(for: targetID) {
            folder = existing
        } else if autoDownload {
            folder = try await download(modelID: targetID)
        } else {
            throw MCPError(
                message: "Whisper model '\(targetID)' is not downloaded yet. Open Settings (⌘,) in Cutboard to download a model, or call download_whisper_model."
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
            wordTimestamps: wordTimestamps,
            clipTimestamps: clipTimestamps,
            noSpeechThreshold: 0.6
        )

        let results: [TranscriptionResult] = try await pipe.transcribe(audioPath: url.path, decodeOptions: options)
        let detectedLang = results.first?.language ?? explicitLang ?? "unknown"

        let tokenRegex = try? NSRegularExpression(pattern: #"<\|[^|]+\|>"#)
        // Common Whisper hallucinations on silence and background noise (YouTube/movie subtitle artifacts; Russian phrases Unicode-escaped).
        let hallucinationRegex = try? NSRegularExpression(
            pattern: "(\u{0441}\u{0443}\u{0431}\u{0442}\u{0438}\u{0442}\u{0440}|\u{0441}\u{0443}\u{0431}\u{0442}[\u{0430}-\u{044F}\u{0451}]+|\u{0441}\u{0443}\u{0431}\u{0440}\u{0438}\u{043A}[\u{0430}-\u{044F}\u{0451}]*|\u{0440}\u{0435}\u{0434}\u{0430}\u{043A}\u{0442}\u{043E}\u{0440}\\s+\u{0441}\u{0443}\u{0431}\u{0442}\u{0438}\u{0442}\u{0440}|\u{043F}\u{0440}\u{043E}\u{0434}\u{043E}\u{043B}\u{0436}\u{0435}\u{043D}\u{0438}\u{0435}\\s+\u{0441}\u{043B}\u{0435}\u{0434}\u{0443}\u{0435}\u{0442}|\u{0441}\u{043F}\u{0430}\u{0441}\u{0438}\u{0431}\u{043E}\\s+\u{0437}\u{0430}\\s+\u{043F}\u{0440}\u{043E}\u{0441}\u{043C}\u{043E}\u{0442}\u{0440}|dimatorzok|amara\\.org|subtitles\\s+by|thank\\s+you\\s+for\\s+watching|^\\W*$)",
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
                // WhisperKit computes `noSpeechProb` across the entire 30-second window, so avoid dropping
                // quiet utterances based on it — only filter out looping segments and phantom subtitle hallucinations.
                if seg.compressionRatio >= 2.4 {
                    continue
                }
                let txt = clean(seg.text)
                guard !txt.isEmpty else { continue }
                if let hallucinationRegex,
                   hallucinationRegex.firstMatch(in: txt, range: NSRange(txt.startIndex..., in: txt)) != nil {
                    continue
                }
                var cleanedWords: [TranscriptWord]? = nil
                if wordTimestamps, let rawWords = seg.words, !rawWords.isEmpty {
                    let mapped: [TranscriptWord] = rawWords.compactMap { w in
                        let cleaned = clean(w.word)
                        guard !cleaned.isEmpty else { return nil }
                        let ws = (Double(w.start) * 1000).rounded() / 1000
                        let we = max(ws, (Double(w.end) * 1000).rounded() / 1000)
                        let prob = (Double(w.probability) * 1000).rounded() / 1000
                        return TranscriptWord(word: cleaned, start: ws, end: we, probability: prob)
                    }
                    if !mapped.isEmpty { cleanedWords = mapped }
                }
                segments.append(TranscriptSegment(
                    start: (Double(seg.start) * 1000).rounded() / 1000,
                    end: (Double(seg.end) * 1000).rounded() / 1000,
                    text: txt,
                    words: cleanedWords
                ))
            }
        }

        let fullText = segments.map(\.text).joined(separator: " ")
        return TranscriptOutput(model: targetID, language: detectedLang, text: fullText, segments: segments)
    }
}
