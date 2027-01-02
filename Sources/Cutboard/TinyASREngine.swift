import AVFoundation
import CTinyASR
import Foundation

/// Built-in TinyASR (INT4 Zipformer + Silero VAD + TinyLID + TinyPar) speech-to-text engine.
/// Weights are downloaded on demand into `~/Library/Application Support/Cutboard/Models/tinyasr/`.
final class TinyASREngine: @unchecked Sendable {
    static let shared = TinyASREngine()

    static let modelPrefix = "tinyasr:"
    static let baseDownloadURL = URL(string: "https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models/")!
    static let vadFileName = "silero_vad.onnx"
    static let lidFileName = "tinylid.bin"
    static let paraFileName = "tinypar.tpar"

    /// Serial high-QoS queue protecting native C handles and running CPU inference off the main thread.
    private let queue = DispatchQueue(label: "app.cutboard.tinyasr.engine", qos: .userInitiated)
    private var loadedPackName: String?
    private var asrHandle: OpaquePointer?
    private var lidHandle: OpaquePointer?

    private init() {}

    deinit {
        unloadASRLocked()
        unloadLIDLocked()
    }

    var modelsDirectoryURL: URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Cutboard/Models/tinyasr", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    /// Extracts and validates the pack name from a `tinyasr:<pack>` model ID.
    static func validPackName(from modelID: String) -> String? {
        guard modelID.hasPrefix(modelPrefix) else { return nil }
        let pack = String(modelID.dropFirst(modelPrefix.count))
        guard !pack.isEmpty else { return nil }
        let valid = pack.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 0x30 && v <= 0x39) // 0-9
                || (v >= 0x41 && v <= 0x5A) // A-Z
                || (v >= 0x61 && v <= 0x7A) // a-z
                || v == 0x5F                // _
                || v == 0x2D                // -
        }
        return valid ? pack : nil
    }

    static func parsePackName(from modelID: String) throws -> String {
        guard let pack = validPackName(from: modelID) else {
            throw MCPError(
                message: "Invalid TinyASR model ID '\(modelID)'. Expected 'tinyasr:<pack>' where <pack> contains only [a-zA-Z0-9_-]."
            )
        }
        return pack
    }

    func isDownloaded(modelID: String) -> Bool {
        guard let packName = Self.validPackName(from: modelID) else { return false }
        let dir = modelsDirectoryURL
        let fm = FileManager.default
        let packPath = dir.appendingPathComponent("\(packName).tzf").path
        let vadPath = dir.appendingPathComponent(Self.vadFileName).path
        return fm.fileExists(atPath: packPath) && fm.fileExists(atPath: vadPath)
    }

    /// Downloads any missing pack and shared support files from Hugging Face and atomically installs them.
    func download(
        modelID: String,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        let packName = try Self.parsePackName(from: modelID)
        let dir = modelsDirectoryURL
        let fm = FileManager.default

        let candidates: [(fileName: String, weight: Double)] = [
            ("\(packName).tzf", 32.0),
            (Self.vadFileName, 2.0),
            (Self.lidFileName, 2.0),
            (Self.paraFileName, 1.0),
        ]

        let missing = candidates.filter { item in
            !fm.fileExists(atPath: dir.appendingPathComponent(item.fileName).path)
        }

        guard !missing.isEmpty else {
            onProgress(1.0)
            return dir
        }

        let totalWeight = missing.reduce(0.0) { $0 + $1.weight }
        var completedWeight = 0.0
        var downloadedFiles: Set<String> = []

        for item in missing {
            let fileName = item.fileName
            let weight = item.weight
            let baseWeight = completedWeight
            let remoteURL = Self.baseDownloadURL.appendingPathComponent("\(fileName).gz")

            let gzURL = try await Self.downloadRemoteFile(from: remoteURL, displayName: "\(fileName).gz") { fileFrac in
                let overall = min(1.0, max(0.0, (baseWeight + weight * fileFrac) / totalWeight))
                onProgress(overall)
            }
            defer { try? fm.removeItem(at: gzURL) }

            let tempOutURL = dir.appendingPathComponent(".tmp-\(UUID().uuidString)-\(fileName)")
            defer {
                if fm.fileExists(atPath: tempOutURL.path) {
                    try? fm.removeItem(at: tempOutURL)
                }
            }

            try await Self.gunzip(from: gzURL, to: tempOutURL)

            let destURL = dir.appendingPathComponent(fileName)
            if fm.fileExists(atPath: destURL.path) {
                _ = try fm.replaceItemAt(destURL, withItemAt: tempOutURL)
            } else {
                try fm.moveItem(at: tempOutURL, to: destURL)
            }

            downloadedFiles.insert(fileName)
            completedWeight += weight
            onProgress(min(1.0, completedWeight / totalWeight))
        }

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            queue.async {
                if downloadedFiles.contains("\(packName).tzf")
                    || downloadedFiles.contains(Self.vadFileName)
                    || downloadedFiles.contains(Self.paraFileName) {
                    if self.loadedPackName == packName || downloadedFiles.contains(Self.vadFileName) || downloadedFiles.contains(Self.paraFileName) {
                        self.unloadASRLocked()
                    }
                }
                if downloadedFiles.contains(Self.lidFileName) || downloadedFiles.contains(Self.vadFileName) {
                    self.unloadLIDLocked()
                }
                cont.resume()
            }
        }

        return dir
    }

    /// Removes a downloaded pack and cleans up shared support files when no packs remain.
    func deleteModel(modelID: String) throws {
        let packName = try Self.parsePackName(from: modelID)
        let dir = modelsDirectoryURL
        let fm = FileManager.default

        let packURL = dir.appendingPathComponent("\(packName).tzf")
        if fm.fileExists(atPath: packURL.path) {
            try fm.removeItem(at: packURL)
        }

        let contents = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        let hasOtherPacks = contents.contains { $0.hasSuffix(".tzf") }
        if !hasOtherPacks {
            for sharedName in [Self.vadFileName, Self.lidFileName, Self.paraFileName] {
                let sharedURL = dir.appendingPathComponent(sharedName)
                if fm.fileExists(atPath: sharedURL.path) {
                    try? fm.removeItem(at: sharedURL)
                }
            }
        }

        queue.async {
            if !hasOtherPacks {
                self.unloadASRLocked()
                self.unloadLIDLocked()
            } else if self.loadedPackName == packName {
                self.unloadASRLocked()
            }
        }
    }

    private final class CancellationFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }
    }

    private struct PCMReaderInputs: @unchecked Sendable {
        let asset: AVURLAsset
        let audioTrack: AVAssetTrack
    }

    /// Transcribes a media file (or its `[start, start+duration]` slice) using TinyASR.
    func transcribe(
        url: URL,
        start: Double?,
        duration: Double?,
        language: String?,
        modelID: String,
        context: String?,
        wordTimestamps: Bool,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> TranscriptOutput {
        try Task.checkCancellation()
        let packName = try Self.parsePackName(from: modelID)
        onProgress?(0.05)
        let (samples, clipStart) = try await Self.extractPCM16kMono(url: url, start: start, duration: duration)
        try Task.checkCancellation()
        onProgress?(0.12)

        let cancelFlag = CancellationFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    do {
                        if cancelFlag.isCancelled { throw CancellationError() }
                        let output = try self.runTranscriptionLocked(
                            samples: samples,
                            clipStart: clipStart,
                            language: language,
                            modelID: modelID,
                            packName: packName,
                            context: context,
                            wordTimestamps: wordTimestamps,
                            cancelFlag: cancelFlag,
                            onProgress: onProgress
                        )
                        continuation.resume(returning: output)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancelFlag.cancel()
        }
    }

    // MARK: - Native Handle Management (must be called on `queue`)

    private func unloadASRLocked() {
        if let handle = asrHandle {
            tinyasr_free(handle)
            asrHandle = nil
            loadedPackName = nil
        }
    }

    private func unloadLIDLocked() {
        if let handle = lidHandle {
            tinylid_free(handle)
            lidHandle = nil
        }
    }

    private func ensureASRLoadedLocked(packName: String) throws -> OpaquePointer {
        if loadedPackName == packName, let handle = asrHandle {
            return handle
        }

        unloadASRLocked()

        let dir = modelsDirectoryURL
        let fm = FileManager.default
        let asrURL = dir.appendingPathComponent("\(packName).tzf")
        let vadURL = dir.appendingPathComponent(Self.vadFileName)
        let paraURL = dir.appendingPathComponent(Self.paraFileName)

        guard fm.fileExists(atPath: asrURL.path), fm.fileExists(atPath: vadURL.path) else {
            throw MCPError(
                message: "TinyASR pack 'tinyasr:\(packName)' is not downloaded yet. Open Settings (⌘,) in Cutboard or call download_whisper_model."
            )
        }

        var errBuf = [CChar](repeating: 0, count: 512)
        guard let handle = tinyasr_load_file(asrURL.path, vadURL.path, &errBuf, errBuf.count) else {
            let reason = String(cString: errBuf)
            throw MCPError(
                message: "Failed to load TinyASR pack 'tinyasr:\(packName)': \(reason.isEmpty ? "unknown error" : reason)"
            )
        }

        if fm.fileExists(atPath: paraURL.path) {
            var paraErr = [CChar](repeating: 0, count: 512)
            _ = tinyasr_set_para_file(handle, paraURL.path, &paraErr, paraErr.count)
        }

        cutboard_tinyasr_enable_gcd_asr(handle)
        asrHandle = handle
        loadedPackName = packName
        return handle
    }

    private func ensureLIDLoadedLocked() -> OpaquePointer? {
        if let handle = lidHandle {
            return handle
        }

        let dir = modelsDirectoryURL
        let lidURL = dir.appendingPathComponent(Self.lidFileName)
        let vadURL = dir.appendingPathComponent(Self.vadFileName)

        guard let lidData = try? Data(contentsOf: lidURL), !lidData.isEmpty else {
            return nil
        }

        let handle: OpaquePointer? = lidData.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            return tinylid_load(ptr, lidData.count)
        }
        guard let handle else { return nil }

        if let vadData = try? Data(contentsOf: vadURL), !vadData.isEmpty {
            vadData.withUnsafeBytes { raw in
                if let ptr = raw.bindMemory(to: UInt8.self).baseAddress {
                    _ = tinylid_set_vad(handle, ptr, vadData.count)
                }
            }
        }

        cutboard_tinyasr_enable_gcd_lid(handle)
        lidHandle = handle
        return handle
    }

    // MARK: - Inference Pipeline (must be called on `queue`)

    private struct TinyASRWordToken: Decodable {
        let text: String
        let start: Double?
        let end: Double?
    }

    private func runTranscriptionLocked(
        samples: [Float],
        clipStart: Double,
        language: String?,
        modelID: String,
        packName: String,
        context: String?,
        wordTimestamps: Bool,
        cancelFlag: CancellationFlag,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) throws -> TranscriptOutput {
        if cancelFlag.isCancelled { throw CancellationError() }
        let models = try ensureASRLoadedLocked(packName: packName)
        if cancelFlag.isCancelled { throw CancellationError() }

        let langCount = tinyasr_lang_count(models)
        var packLanguages: [String] = []
        packLanguages.reserveCapacity(Int(langCount))
        for i in 0..<langCount {
            if let cStr = tinyasr_lang(models, i) {
                packLanguages.append(String(cString: cStr))
            }
        }

        let resolvedLang = try resolveLanguageLocked(
            requested: language,
            packLanguages: packLanguages,
            modelID: modelID,
            samples: samples
        )
        if cancelFlag.isCancelled { throw CancellationError() }

        guard !samples.isEmpty else {
            onProgress?(0.99)
            return TranscriptOutput(model: modelID, language: resolvedLang, text: "", segments: [])
        }

        var errBuf = [CChar](repeating: 0, count: 512)
        guard let session = tinyasr_file_new(models, resolvedLang, 0, &errBuf, errBuf.count) else {
            let reason = String(cString: errBuf)
            throw MCPError(
                message: "Failed to initialize TinyASR session for '\(modelID)' (\(resolvedLang)): \(reason.isEmpty ? "unknown error" : reason)"
            )
        }
        defer { tinyasr_file_free(session) }

        if let trimmedContext = context?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmedContext.isEmpty {
            tinyasr_file_set_context(session, trimmedContext, nil, nil, 0)
        }

        let canonicalLang = tinyasr_file_lang(session).map { String(cString: $0) } ?? resolvedLang
        let decoder = JSONDecoder()
        var rawTokens: [TinyASRWordToken] = []

        func drainSession() {
            while let cJson = tinyasr_file_next(session) {
                let jsonStr = String(cString: cJson)
                if let data = jsonStr.data(using: .utf8),
                   let decoded = try? decoder.decode([TinyASRWordToken].self, from: data) {
                    rawTokens.append(contentsOf: decoded)
                }
            }
        }

        let chunkSize = 16_000 // 1 second at 16 kHz for smooth progress updates
        var maxReported = 0.12
        var aborted = false
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            var offset = 0
            while offset < buf.count {
                if cancelFlag.isCancelled {
                    aborted = true
                    return
                }
                let count = min(chunkSize, buf.count - offset)
                tinyasr_file_push(session, base.advanced(by: offset), count)
                drainSession()
                let pushFrac = Double(offset + count) / Double(max(1, samples.count))
                let engineFrac = Double(tinyasr_file_progress(session))
                let frac = engineFrac >= 0 ? max(0, min(1, max(engineFrac, pushFrac * 0.85))) : pushFrac
                let reported = min(0.96, max(0.12, 0.12 + 0.84 * frac))
                if reported > maxReported {
                    maxReported = reported
                    onProgress?(reported)
                }
                offset += count
            }
        }
        if aborted || cancelFlag.isCancelled {
            throw CancellationError()
        }
        tinyasr_file_finish(session)
        drainSession()
        if cancelFlag.isCancelled {
            throw CancellationError()
        }
        onProgress?(0.99)

        let segments = Self.buildSegments(
            from: rawTokens,
            clipStart: clipStart,
            wordTimestamps: wordTimestamps
        )
        let fullText = segments.map(\.text).joined(separator: " ")
        return TranscriptOutput(
            model: modelID,
            language: canonicalLang,
            text: fullText,
            segments: segments
        )
    }

    private func resolveLanguageLocked(
        requested: String?,
        packLanguages: [String],
        modelID: String,
        samples: [Float]
    ) throws -> String {
        let trimmed = requested?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let req = trimmed, !req.isEmpty, req.lowercased() != "auto" {
            if let exact = packLanguages.first(where: { $0.caseInsensitiveCompare(req) == .orderedSame }) {
                return exact
            }
            let reqLower = req.lowercased()
            if let prefixMatch = packLanguages.first(where: { $0.lowercased().hasPrefix(reqLower + "-") }) {
                return prefixMatch
            }

            let suggestedPacks = WhisperModelSpec.tinyASRModels.filter { spec in
                guard let langs = spec.languages else { return false }
                return langs.contains { code in
                    code.caseInsensitiveCompare(req) == .orderedSame
                        || code.lowercased().hasPrefix(reqLower + "-")
                }
            }.map(\.id)

            let supportedList = packLanguages.isEmpty ? "none" : packLanguages.joined(separator: ", ")
            let suggestion: String
            if !suggestedPacks.isEmpty {
                suggestion = " Suggested pack for '\(req)': \(suggestedPacks.joined(separator: ", "))."
            } else {
                suggestion = " Consider using WhisperKit for '\(req)'."
            }
            throw MCPError(
                message: "TinyASR pack '\(modelID)' does not support language '\(req)'. Supported languages: \(supportedList).\(suggestion)"
            )
        }

        if packLanguages.count == 1 {
            return packLanguages[0]
        }

        if !samples.isEmpty, !packLanguages.isEmpty, let lid = ensureLIDLoadedLocked() {
            let candidates = packLanguages.joined(separator: ",")
            var langOut = [CChar](repeating: 0, count: 64)
            var prob: Float = 0
            let rc = samples.withUnsafeBufferPointer { buf -> Int32 in
                guard let base = buf.baseAddress else { return 0 }
                return tinylid_detect(lid, base, buf.count, candidates, &langOut, langOut.count, &prob)
            }
            if rc == 1 {
                let detected = String(cString: langOut)
                if !detected.isEmpty {
                    return detected
                }
            }
        }

        return packLanguages.first ?? "en"
    }

    private static func buildSegments(
        from tokens: [TinyASRWordToken],
        clipStart: Double,
        wordTimestamps: Bool
    ) -> [TranscriptSegment] {
        let sentenceEnders: Set<Character> = [".", "?", "!", "。", "？", "！"]
        var segments: [TranscriptSegment] = []
        var currentWords: [TranscriptWord] = []

        func flush() {
            guard let first = currentWords.first, let last = currentWords.last else { return }
            let text = currentWords.map(\.word).joined(separator: " ")
            segments.append(
                TranscriptSegment(
                    start: first.start,
                    end: last.end,
                    text: text,
                    words: wordTimestamps ? currentWords : nil
                )
            )
            currentWords.removeAll(keepingCapacity: true)
        }

        for token in tokens {
            let trimmed = token.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                if token.text.contains("\n") {
                    flush()
                }
                continue
            }

            let rawStart = token.start ?? currentWords.last.map { $0.end - clipStart } ?? 0
            let rawEnd = token.end ?? rawStart
            let ws = ((rawStart + clipStart) * 1000).rounded() / 1000
            let we = max(ws, ((rawEnd + clipStart) * 1000).rounded() / 1000)

            if let prev = currentWords.last, (ws - prev.end) >= 0.85 {
                flush()
            }

            currentWords.append(TranscriptWord(word: trimmed, start: ws, end: we, probability: nil))

            let endsSentence = trimmed.last.map { sentenceEnders.contains($0) } ?? false
            if (endsSentence && currentWords.count >= 2) || currentWords.count >= 12 {
                flush()
            }
        }

        flush()
        return segments
    }

    // MARK: - Audio Extraction

    private static func extractPCM16kMono(
        url: URL,
        start: Double?,
        duration: Double?
    ) async throws -> (samples: [Float], clipStart: Double) {
        try Task.checkCancellation()
        let clipStart = max(0, start ?? 0)
        if let duration, duration <= 0 {
            return ([], clipStart)
        }

        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        try Task.checkCancellation()
        guard let track = tracks.first else {
            throw MCPError(message: "No audio track found in '\(url.lastPathComponent)'.")
        }

        let timeRange: CMTimeRange?
        if start != nil || duration != nil {
            let startCM = CMTime(seconds: clipStart, preferredTimescale: 600)
            let durCM: CMTime
            if let duration, duration > 0 {
                durCM = CMTime(seconds: duration, preferredTimescale: 600)
            } else {
                let totalDur = try await asset.load(.duration)
                try Task.checkCancellation()
                let rem = CMTimeSubtract(totalDur, startCM)
                if CMTimeCompare(rem, .zero) <= 0 {
                    return ([], clipStart)
                }
                durCM = rem
            }
            timeRange = CMTimeRange(start: startCM, duration: durCM)
        } else {
            timeRange = nil
        }

        let inputs = PCMReaderInputs(asset: asset, audioTrack: track)
        let cancelFlag = CancellationFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        if cancelFlag.isCancelled { throw CancellationError() }
                        let reader = try AVAssetReader(asset: inputs.asset)
                        if let timeRange {
                            reader.timeRange = timeRange
                        }

                        let outputSettings: [String: Any] = [
                            AVFormatIDKey: kAudioFormatLinearPCM,
                            AVSampleRateKey: 16_000,
                            AVNumberOfChannelsKey: 1,
                            AVLinearPCMBitDepthKey: 32,
                            AVLinearPCMIsFloatKey: true,
                            AVLinearPCMIsBigEndianKey: false,
                            AVLinearPCMIsNonInterleaved: false,
                        ]
                        let output = AVAssetReaderAudioMixOutput(audioTracks: [inputs.audioTrack], audioSettings: outputSettings)
                        output.alwaysCopiesSampleData = false
                        guard reader.canAdd(output) else {
                            throw MCPError(message: "Failed to configure 16 kHz PCM audio reader for '\(url.lastPathComponent)'.")
                        }
                        reader.add(output)

                        guard reader.startReading() else {
                            let reason = reader.error?.localizedDescription ?? "unknown error"
                            throw MCPError(message: "Failed to start audio reader for '\(url.lastPathComponent)': \(reason)")
                        }

                        var samples: [Float] = []
                        samples.reserveCapacity(16_000 * 30)

                        while let sampleBuffer = output.copyNextSampleBuffer() {
                            if cancelFlag.isCancelled {
                                reader.cancelReading()
                                throw CancellationError()
                            }
                            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
                            let totalBytes = CMBlockBufferGetDataLength(blockBuffer)
                            let count = totalBytes / MemoryLayout<Float>.size
                            guard count > 0 else { continue }
                            let copyBytes = count * MemoryLayout<Float>.size
                            let startIndex = samples.count
                            samples.append(contentsOf: repeatElement(0, count: count))
                            let status = samples.withUnsafeMutableBytes { raw -> OSStatus in
                                guard let base = raw.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
                                return CMBlockBufferCopyDataBytes(
                                    blockBuffer,
                                    atOffset: 0,
                                    dataLength: copyBytes,
                                    destination: base.advanced(by: startIndex * MemoryLayout<Float>.size)
                                )
                            }
                            if status != kCMBlockBufferNoErr {
                                samples.removeLast(count)
                            }
                        }

                        if cancelFlag.isCancelled {
                            reader.cancelReading()
                            throw CancellationError()
                        }

                        if reader.status == .failed {
                            let reason = reader.error?.localizedDescription ?? "unknown error"
                            throw MCPError(message: "Audio extraction failed: \(reason)")
                        }

                        continuation.resume(returning: (samples, clipStart))
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancelFlag.cancel()
        }
    }

    // MARK: - Download & Decompression Helpers

    private static func downloadRemoteFile(
        from url: URL,
        displayName: String,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let delegate = FileDownloadDelegate(displayName: displayName, onProgress: onProgress)
            delegate.start(url: url, continuation: continuation)
        }
    }

    private static func gunzip(from gzURL: URL, to outURL: URL) async throws {
        try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            fm.createFile(atPath: outURL.path, contents: nil)
            let outHandle = try FileHandle(forWritingTo: outURL)
            defer { try? outHandle.close() }

            let errPipe = Pipe()
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/gunzip")
            proc.arguments = ["-c", gzURL.path]
            proc.standardOutput = outHandle
            proc.standardError = errPipe

            try proc.run()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else {
                let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                throw MCPError(
                    message: "Failed to decompress \(gzURL.lastPathComponent): \(errText.isEmpty ? "exit status \(proc.terminationStatus)" : errText)"
                )
            }
        }.value
    }

    private final class FileDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        private let displayName: String
        private let onProgress: @Sendable (Double) -> Void
        private let lock = NSLock()
        private var continuation: CheckedContinuation<URL, Error>?
        private var stagedURL: URL?

        init(displayName: String, onProgress: @escaping @Sendable (Double) -> Void) {
            self.displayName = displayName
            self.onProgress = onProgress
        }

        func start(url: URL, continuation: CheckedContinuation<URL, Error>) {
            lock.lock()
            self.continuation = continuation
            lock.unlock()

            let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
            let task = session.downloadTask(with: url)
            task.resume()
            session.finishTasksAndInvalidate()
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didWriteData bytesWritten: Int64,
            totalBytesWritten: Int64,
            totalBytesExpectedToWrite: Int64
        ) {
            if totalBytesExpectedToWrite > 0 {
                let frac = min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
                onProgress(frac)
            }
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didFinishDownloadingTo location: URL
        ) {
            if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                finish(with: .failure(MCPError(
                    message: "Failed to download \(displayName) (HTTP \(http.statusCode))."
                )))
                return
            }

            let tempDest = FileManager.default.temporaryDirectory
                .appendingPathComponent("cutboard-tinyasr-\(UUID().uuidString).gz")
            do {
                try FileManager.default.moveItem(at: location, to: tempDest)
                lock.lock()
                stagedURL = tempDest
                lock.unlock()
            } catch {
                finish(with: .failure(error))
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error {
                lock.lock()
                let file = stagedURL
                stagedURL = nil
                lock.unlock()
                if let file {
                    try? FileManager.default.removeItem(at: file)
                }
                finish(with: .failure(error))
                return
            }

            lock.lock()
            let file = stagedURL
            stagedURL = nil
            lock.unlock()

            if let file {
                finish(with: .success(file))
            } else {
                finish(with: .failure(MCPError(message: "Download of \(displayName) completed without a file.")))
            }
        }

        func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
            finish(with: .failure(
                error ?? MCPError(message: "URLSession became invalid while downloading \(displayName).")
            ))
        }

        private func finish(with result: Result<URL, Error>) {
            lock.lock()
            let cont = continuation
            continuation = nil
            lock.unlock()
            cont?.resume(with: result)
        }
    }
}
