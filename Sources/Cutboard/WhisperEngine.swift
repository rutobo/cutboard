import AVFoundation
import Foundation
import WhisperKit

extension Notification.Name {
    static let whisperModelsDidChange = Notification.Name("CutboardWhisperModelsDidChange")
}

/// Built-in speech-to-text backend selection.
enum SpeechEngine: String, CaseIterable, Codable {
    case whisperkit = "whisperkit"
    case tinyasr = "tinyasr"

    var title: String {
        switch self {
        case .whisperkit: return "WhisperKit (CoreML — Precision)"
        case .tinyasr: return "TinyASR (CPU — Fast, ~32 MB)"
        }
    }
}

/// Description of an available speech recognition model/pack that the user can download.
struct WhisperModelSpec: Equatable, Hashable {
    let id: String
    let title: String
    let sizeLabel: String
    let note: String
    let engine: SpeechEngine
    let languages: [String]?

    init(
        id: String,
        title: String,
        sizeLabel: String,
        note: String,
        engine: SpeechEngine = .whisperkit,
        languages: [String]? = nil
    ) {
        self.id = id
        self.title = title
        self.sizeLabel = sizeLabel
        self.note = note
        self.engine = engine
        self.languages = languages
    }

    static let whisperModels: [WhisperModelSpec] = [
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

    static let tinyASRModels: [WhisperModelSpec] = [
        WhisperModelSpec(
            id: "tinyasr:en-ru-uk",
            title: "EN / RU / UK",
            sizeLabel: "~32 MB",
            note: "Fast CPU (~150× RT) · English, Russian, Ukrainian",
            engine: .tinyasr,
            languages: ["en", "ru", "uk"]
        ),
        WhisperModelSpec(
            id: "tinyasr:en-es-it-pt",
            title: "EN / ES / IT / PT",
            sizeLabel: "~31 MB",
            note: "Fast CPU (~150× RT) · English, Spanish, Italian, Portuguese",
            engine: .tinyasr,
            languages: ["en", "es", "it", "pt"]
        ),
        WhisperModelSpec(
            id: "tinyasr:fr-de",
            title: "FR / DE",
            sizeLabel: "~31 MB",
            note: "Fast CPU (~150× RT) · French, German",
            engine: .tinyasr,
            languages: ["fr", "de"]
        ),
        WhisperModelSpec(
            id: "tinyasr:kk-ky",
            title: "KK / KY",
            sizeLabel: "~36 MB",
            note: "Fast CPU (~150× RT) · Kazakh, Kyrgyz",
            engine: .tinyasr,
            languages: ["kk", "ky"]
        ),
        WhisperModelSpec(
            id: "tinyasr:zh",
            title: "Chinese (ZH)",
            sizeLabel: "~36 MB",
            note: "Fast CPU (~150× RT) · Mandarin Chinese",
            engine: .tinyasr,
            languages: ["zh"]
        ),
        WhisperModelSpec(
            id: "tinyasr:ja",
            title: "Japanese (JA)",
            sizeLabel: "~37 MB",
            note: "Fast CPU (~150× RT) · Japanese",
            engine: .tinyasr,
            languages: ["ja"]
        ),
        WhisperModelSpec(
            id: "tinyasr:ko",
            title: "Korean (KO)",
            sizeLabel: "~36 MB",
            note: "Fast CPU (~150× RT) · Korean",
            engine: .tinyasr,
            languages: ["ko"]
        ),
        WhisperModelSpec(
            id: "tinyasr:th-lo",
            title: "TH / LO",
            sizeLabel: "~35 MB",
            note: "Fast CPU (~150× RT) · Thai, Lao",
            engine: .tinyasr,
            languages: ["th", "lo"]
        ),
        WhisperModelSpec(
            id: "tinyasr:pl-cs-sk",
            title: "PL / CS / SK",
            sizeLabel: "~30 MB",
            note: "Fast CPU (~150× RT) · Polish, Czech, Slovak",
            engine: .tinyasr,
            languages: ["pl", "cs", "sk"]
        ),
        WhisperModelSpec(
            id: "tinyasr:tr-az",
            title: "TR / AZ",
            sizeLabel: "~30 MB",
            note: "Fast CPU (~150× RT) · Turkish, Azerbaijani",
            engine: .tinyasr,
            languages: ["tr", "az"]
        ),
        WhisperModelSpec(
            id: "tinyasr:nl-sv-no-da-is-af",
            title: "NL / SV / NO / DA",
            sizeLabel: "~37 MB",
            note: "Fast CPU (~150× RT) · Dutch & Nordic",
            engine: .tinyasr,
            languages: ["nl", "sv", "no", "da", "is", "af"]
        ),
        WhisperModelSpec(
            id: "tinyasr:ar",
            title: "Arabic (AR)",
            sizeLabel: "~30 MB",
            note: "Fast CPU (~150× RT) · Arabic",
            engine: .tinyasr,
            languages: ["ar"]
        ),
        WhisperModelSpec(
            id: "tinyasr:hi-mr-ur",
            title: "HI / MR / UR",
            sizeLabel: "~30 MB",
            note: "Fast CPU (~150× RT) · Hindi, Marathi, Urdu",
            engine: .tinyasr,
            languages: ["hi", "mr", "ur"]
        ),
        WhisperModelSpec(
            id: "tinyasr:vi",
            title: "Vietnamese (VI)",
            sizeLabel: "~35 MB",
            note: "Fast CPU (~150× RT) · Vietnamese",
            engine: .tinyasr,
            languages: ["vi"]
        ),
    ]

    static let all: [WhisperModelSpec] = whisperModels + tinyASRModels
    static let defaultWhisperModel = whisperModels[3]
    static let defaultTinyASRModel = tinyASRModels[0]
    static let defaultModel = defaultWhisperModel

    static func models(for engine: SpeechEngine) -> [WhisperModelSpec] {
        engine == .tinyasr ? tinyASRModels : whisperModels
    }

    static func engine(for modelID: String) -> SpeechEngine {
        modelID.hasPrefix("tinyasr:") ? .tinyasr : .whisperkit
    }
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

/// Manager for local speech recognition models (WhisperKit CoreML and TinyASR CPU) and native transcription.
/// Model weights are stored outside `Cutboard.app` in `~/Library/Application Support/Cutboard/Models/`.
@MainActor
final class WhisperModelManager {
    static let shared = WhisperModelManager()

    private let engineKey = "speechSelectedEngine"
    private let selectedWhisperKey = "whisperSelectedModelID"
    private let selectedTinyASRKey = "tinyasrSelectedModelID"
    private let languageKey = "whisperSelectedLanguage"

    /// Currently active speech recognition engine.
    var selectedEngine: SpeechEngine {
        didSet {
            guard selectedEngine != oldValue else { return }
            UserDefaults.standard.set(selectedEngine.rawValue, forKey: engineKey)
            NotificationCenter.default.post(name: .whisperModelsDidChange, object: self)
        }
    }

    /// Selected WhisperKit CoreML model ID.
    var selectedWhisperModelID: String {
        didSet {
            guard selectedWhisperModelID != oldValue else { return }
            UserDefaults.standard.set(selectedWhisperModelID, forKey: selectedWhisperKey)
            if loadedModelID != selectedWhisperModelID {
                loadedPipe = nil
                loadedModelID = nil
            }
            NotificationCenter.default.post(name: .whisperModelsDidChange, object: self)
        }
    }

    /// Selected TinyASR pack model ID (e.g. `"tinyasr:en-ru-uk"`).
    var selectedTinyASRModelID: String {
        didSet {
            guard selectedTinyASRModelID != oldValue else { return }
            UserDefaults.standard.set(selectedTinyASRModelID, forKey: selectedTinyASRKey)
            NotificationCenter.default.post(name: .whisperModelsDidChange, object: self)
        }
    }

    /// Currently selected model for the active engine. Assigning updates the matching engine's selection and activates it.
    var selectedModelID: String {
        get {
            selectedEngine == .tinyasr ? selectedTinyASRModelID : selectedWhisperModelID
        }
        set {
            let targetEngine = WhisperModelSpec.engine(for: newValue)
            if targetEngine == .tinyasr {
                if selectedTinyASRModelID != newValue {
                    selectedTinyASRModelID = newValue
                }
            } else {
                if selectedWhisperModelID != newValue {
                    selectedWhisperModelID = newValue
                }
            }
            if selectedEngine != targetEngine {
                selectedEngine = targetEngine
            }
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
        if let savedEngine = UserDefaults.standard.string(forKey: engineKey).flatMap(SpeechEngine.init(rawValue:)) {
            selectedEngine = savedEngine
        } else {
            selectedEngine = .whisperkit
        }

        let savedWhisper = UserDefaults.standard.string(forKey: selectedWhisperKey)
        if let savedWhisper, WhisperModelSpec.whisperModels.contains(where: { $0.id == savedWhisper }) {
            selectedWhisperModelID = savedWhisper
        } else {
            selectedWhisperModelID = WhisperModelSpec.defaultWhisperModel.id
        }

        let savedTinyASR = UserDefaults.standard.string(forKey: selectedTinyASRKey)
        if let savedTinyASR, TinyASREngine.validPackName(from: savedTinyASR) != nil {
            selectedTinyASRModelID = savedTinyASR
        } else {
            selectedTinyASRModelID = WhisperModelSpec.defaultTinyASRModel.id
        }

        let savedLang = UserDefaults.standard.string(forKey: languageKey)
        if let savedLang, WhisperLanguage.all.contains(where: { $0.code == savedLang }) {
            selectedLanguageCode = savedLang
        } else {
            selectedLanguageCode = WhisperLanguage.defaultLanguage.code
        }
    }

    var selectedSpec: WhisperModelSpec {
        if let spec = WhisperModelSpec.all.first(where: { $0.id == selectedModelID }) {
            return spec
        }
        return selectedEngine == .tinyasr ? .defaultTinyASRModel : .defaultWhisperModel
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
        if WhisperModelSpec.engine(for: modelID) == .tinyasr {
            return TinyASREngine.shared.isDownloaded(modelID: modelID)
        }
        return localFolder(for: modelID) != nil
    }

    /// Download the selected model or pack with progress reporting (0...1).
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
            if WhisperModelSpec.engine(for: modelID) == .tinyasr {
                return try await TinyASREngine.shared.download(modelID: modelID) { frac in
                    Task { @MainActor in
                        WhisperModelManager.shared.downloadProgress = frac
                        onProgress?(frac)
                        NotificationCenter.default.post(name: .whisperModelsDidChange, object: WhisperModelManager.shared)
                    }
                }
            }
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

    /// Delete a downloaded model or pack from disk.
    func deleteModel(_ modelID: String) throws {
        if WhisperModelSpec.engine(for: modelID) == .tinyasr {
            try TinyASREngine.shared.deleteModel(modelID: modelID)
            NotificationCenter.default.post(name: .whisperModelsDidChange, object: self)
            return
        }
        guard let folder = localFolder(for: modelID) else { return }
        if loadedModelID == modelID {
            loadedPipe = nil
            loadedModelID = nil
        }
        try FileManager.default.removeItem(at: folder)
        NotificationCenter.default.post(name: .whisperModelsDidChange, object: self)
    }

    /// Transcribe a media file (or its `[start, start+duration]` segment) using WhisperKit or TinyASR.
    func transcribe(
        url: URL,
        start: Double? = nil,
        duration: Double? = nil,
        language: String? = nil,
        modelID: String? = nil,
        engine: SpeechEngine? = nil,
        context: String? = nil,
        autoDownload: Bool = false,
        wordTimestamps: Bool = true,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> TranscriptOutput {
        let normalizedModelID = modelID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? modelID?.trimmingCharacters(in: .whitespacesAndNewlines)
            : nil

        let effectiveEngine: SpeechEngine
        if let mid = normalizedModelID {
            let inferred = WhisperModelSpec.engine(for: mid)
            if let explicit = engine, explicit != inferred {
                throw MCPError(
                    message: "Requested engine '\(explicit.rawValue)' conflicts with model_id '\(mid)' (belongs to '\(inferred.rawValue)')."
                )
            }
            effectiveEngine = inferred
        } else {
            effectiveEngine = engine ?? selectedEngine
        }

        let targetID = normalizedModelID
            ?? (effectiveEngine == .tinyasr ? selectedTinyASRModelID : selectedWhisperModelID)

        let rawLang = (language?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? selectedLanguageCode
        let explicitLang = (rawLang != "auto") ? rawLang : nil

        if effectiveEngine == .tinyasr {
            _ = try TinyASREngine.parsePackName(from: targetID)
            if !TinyASREngine.shared.isDownloaded(modelID: targetID) {
                if autoDownload {
                    _ = try await download(modelID: targetID)
                } else {
                    throw MCPError(
                        message: "TinyASR pack '\(targetID)' is not downloaded yet. Open Settings (⌘,) in Cutboard to download it, or call download_whisper_model(model_id: \"\(targetID)\")."
                    )
                }
            }
            return try await TinyASREngine.shared.transcribe(
                url: url,
                start: start,
                duration: duration,
                language: explicitLang,
                modelID: targetID,
                context: context,
                wordTimestamps: wordTimestamps,
                onProgress: onProgress
            )
        }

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

        onProgress?(0.06)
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
        onProgress?(0.15)

        let expectedDuration: Double
        if let d = duration, d > 0 {
            expectedDuration = d
        } else if let cmDur = try? await AVURLAsset(url: url).load(.duration), cmDur.seconds.isFinite, cmDur.seconds > 0 {
            expectedDuration = cmDur.seconds
        } else {
            expectedDuration = 30.0
        }

        final class MonotonicProgress: @unchecked Sendable {
            private let lock = NSLock()
            private var maxReported: Double
            init(initial: Double) { self.maxReported = initial }
            func advance(to candidate: Double, minStep: Double) -> Double? {
                lock.lock()
                defer { lock.unlock() }
                guard candidate > maxReported + minStep else { return nil }
                maxReported = candidate
                return candidate
            }
        }
        let progressTracker = MonotonicProgress(initial: 0.15)

        var clipTimestamps: [Float] = []
        if let s = start {
            clipTimestamps.append(Float(max(0, s)))
            if let d = duration, d > 0 {
                clipTimestamps.append(Float(max(0, s + d)))
            }
        }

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

        try Task.checkCancellation()
        let results: [TranscriptionResult] = try await pipe.transcribe(
            audioPath: url.path,
            decodeOptions: options,
            callback: { progress in
                if Task.isCancelled { return false }
                let approxSec = Double(progress.windowId) * 30.0 + min(28.0, Double(progress.tokens.count) * 0.25)
                let frac = min(0.96, max(0.15, 0.15 + 0.81 * (approxSec / max(expectedDuration, 1.0))))
                if let reported = progressTracker.advance(to: frac, minStep: 0.01) {
                    onProgress?(reported)
                }
                return nil
            }
        )
        if Task.isCancelled { throw CancellationError() }
        onProgress?(0.99)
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
