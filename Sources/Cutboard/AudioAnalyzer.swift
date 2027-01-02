import Accelerate
import AVFoundation
import CoreMedia
import Foundation

/// Native audio analyzer powered by AVFoundation + Accelerate (`vDSP`).
/// Detects speech/silence intervals, loudness statistics (RMS/peak/noise floor),
/// optional onset/beat timestamps + BPM estimate, and a downsampled loudness envelope.
enum AudioAnalyzer {
    struct SpeechInterval: Sendable {
        let start: Double
        let end: Double
        let duration: Double
        let meanDB: Double
        let peakDB: Double
    }

    struct SilenceInterval: Sendable {
        let start: Double
        let end: Double
        let duration: Double
        let meanDB: Double
    }

    struct PeakEvent: Sendable {
        let time: Double
        let db: Double
    }

    struct EnvelopePoint: Sendable {
        let time: Double
        let rmsDB: Double
        let peakDB: Double
    }

    struct Options: Sendable {
        var start: Double = 0
        var duration: Double? = nil
        var silenceThresholdDB: Double = -38.0
        var minSilenceDuration: Double = 0.35
        var minSpeechDuration: Double = 0.15
        var windowMs: Double = 50.0
        var detectBeats: Bool = false
        var includeEnvelope: Bool = false
    }

    struct Output: Sendable {
        let sourceStart: Double
        let duration: Double
        let sampleRate: Double
        let meanDB: Double
        let peakDB: Double
        let noiseFloorDB: Double
        let silenceRatio: Double
        let speechIntervals: [SpeechInterval]
        let silenceIntervals: [SilenceInterval]
        let beats: [Double]?
        let estimatedBPM: Double?
        let peaks: [PeakEvent]?
        let envelope: [EnvelopePoint]?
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

    private struct ReaderInputs: @unchecked Sendable {
        let asset: AVURLAsset
        let audioTrack: AVAssetTrack
    }

    private struct WindowStats {
        let start: Double
        let end: Double
        let sampleCount: Int
        let rms: Float
        let rmsDB: Double
        let peakDB: Double
    }

    private struct BeatFrame {
        let time: Double
        let energy: Double
        let rmsDB: Double
        let peakDB: Double
    }

    private struct RawRun {
        var isSpeech: Bool
        var startIdx: Int
        var endIdx: Int // exclusive
    }

    /// Dedicated queue outside Swift's cooperative thread pool for blocking `AVAssetReader` work.
    private static let workQueue = DispatchQueue(
        label: "app.cutboard.audio-analyzer",
        qos: .userInitiated
    )

    static func analyze(url: URL, options: Options = Options()) async throws -> Output {
        let asset = AVURLAsset(
            url: url,
            options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]
        )
        let rawDuration = try await asset.load(.duration)
        let fileDuration = CMTimeGetSeconds(rawDuration)
        guard fileDuration.isFinite, fileDuration > 0 else {
            throw MCPError(message: "Audio source has zero or unknown duration.")
        }

        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let audioTrack = tracks.first else {
            throw MCPError(message: "Source has no audio track.")
        }

        let clampedStart = max(0.0, min(options.start, fileDuration))
        let maxSpan = max(0.0, fileDuration - clampedStart)
        guard maxSpan > 1e-4 else {
            throw MCPError(
                message: "Requested audio range starts at or beyond the end of the file (duration: \(round3(fileDuration))s)."
            )
        }

        let span: Double
        if let reqDur = options.duration {
            guard reqDur.isFinite, reqDur > 0 else {
                throw MCPError(message: "'duration' must be a positive number.")
            }
            span = min(reqDur, maxSpan)
        } else {
            span = maxSpan
        }

        var normalized = options
        normalized.start = clampedStart
        normalized.duration = span
        normalized.silenceThresholdDB = min(max(options.silenceThresholdDB, -90.0), -3.0)
        normalized.minSilenceDuration = min(max(options.minSilenceDuration, 0.05), 30.0)
        normalized.minSpeechDuration = min(max(options.minSpeechDuration, 0.02), 30.0)
        normalized.windowMs = min(max(options.windowMs, 10.0), 500.0)

        try Task.checkCancellation()
        let inputs = ReaderInputs(asset: asset, audioTrack: audioTrack)
        let cancelFlag = CancellationFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                workQueue.async {
                    do {
                        if cancelFlag.isCancelled { throw CancellationError() }
                        let result = try analyzeSync(
                            inputs: inputs,
                            clampedStart: clampedStart,
                            span: span,
                            options: normalized,
                            cancelFlag: cancelFlag
                        )
                        continuation.resume(returning: result)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancelFlag.cancel()
        }
    }

    // MARK: - Synchronous Reader + vDSP Processing

    private static func analyzeSync(
        inputs: ReaderInputs,
        clampedStart: Double,
        span: Double,
        options: Options,
        cancelFlag: CancellationFlag
    ) throws -> Output {
        let sampleRate = 16_000.0
        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: inputs.asset)
        } catch {
            throw MCPError(message: "Failed to create audio reader: \(error.localizedDescription)")
        }

        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: clampedStart, preferredTimescale: 600),
            duration: CMTime(seconds: span, preferredTimescale: 600)
        )

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderAudioMixOutput(
            audioTracks: [inputs.audioTrack],
            audioSettings: audioSettings
        )
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw MCPError(message: "Failed to attach audio reader output.")
        }
        reader.add(output)
        guard reader.startReading() else {
            let detail = reader.error?.localizedDescription ?? "unknown error"
            throw MCPError(message: "Failed to start audio reader: \(detail)")
        }

        let windowSamples = max(160, Int((sampleRate * options.windowMs / 1000.0).rounded()))
        var windowBuf = [Float](repeating: 0, count: windowSamples)
        var windowFill = 0

        let beatSamples = 320 // 20 ms at 16 kHz (50 Hz onset envelope)
        var beatBuf = [Float](repeating: 0, count: options.detectBeats ? beatSamples : 0)
        var beatFill = 0

        var chunkBuf: [Float] = []
        var windows: [WindowStats] = []
        windows.reserveCapacity(max(16, Int(span * 1000.0 / options.windowMs) + 4))

        var beatFrames: [BeatFrame] = []
        if options.detectBeats {
            beatFrames.reserveCapacity(max(16, Int(span * 50.0) + 4))
        }

        let rangeEnd = clampedStart + span
        var totalSamplesProcessed = 0
        var totalEnergySum = 0.0
        var globalPeak: Float = 0.0

        func flushWindow(count: Int, endSampleIndex: Int) {
            guard count > 0 else { return }
            var rms: Float = 0
            var peak: Float = 0
            windowBuf.withUnsafeBufferPointer { ptr in
                guard let base = ptr.baseAddress else { return }
                vDSP_rmsqv(base, 1, &rms, vDSP_Length(count))
                vDSP_maxmgv(base, 1, &peak, vDSP_Length(count))
            }
            if !rms.isFinite { rms = 0 }
            if !peak.isFinite { peak = 0 }
            let startSample = endSampleIndex - count
            let wStart = min(rangeEnd, clampedStart + Double(startSample) / sampleRate)
            let wEnd = min(rangeEnd, clampedStart + Double(endSampleIndex) / sampleRate)
            if wEnd > wStart + 1e-6 {
                windows.append(WindowStats(
                    start: wStart,
                    end: wEnd,
                    sampleCount: count,
                    rms: rms,
                    rmsDB: toDB(rms),
                    peakDB: toDB(peak)
                ))
            }
            totalEnergySum += Double(rms) * Double(rms) * Double(count)
            if peak > globalPeak { globalPeak = peak }
        }

        func flushBeatFrame(count: Int, endSampleIndex: Int) {
            guard options.detectBeats, count > 0 else { return }
            var rms: Float = 0
            var peak: Float = 0
            beatBuf.withUnsafeBufferPointer { ptr in
                guard let base = ptr.baseAddress else { return }
                vDSP_rmsqv(base, 1, &rms, vDSP_Length(count))
                vDSP_maxmgv(base, 1, &peak, vDSP_Length(count))
            }
            if !rms.isFinite { rms = 0 }
            if !peak.isFinite { peak = 0 }
            let startSample = endSampleIndex - count
            let t = min(rangeEnd, clampedStart + Double(startSample) / sampleRate)
            let energy = Double(rms) * Double(rms)
            beatFrames.append(BeatFrame(
                time: t,
                energy: energy,
                rmsDB: toDB(rms),
                peakDB: toDB(peak)
            ))
        }

        while let sampleBuffer = output.copyNextSampleBuffer() {
            if cancelFlag.isCancelled {
                reader.cancelReading()
                throw CancellationError()
            }
            autoreleasepool {
                guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
                let byteLen = CMBlockBufferGetDataLength(blockBuffer)
                let sampleCount = byteLen / MemoryLayout<Float>.size
                guard sampleCount > 0 else { return }

                if chunkBuf.count < sampleCount {
                    chunkBuf = [Float](repeating: 0, count: sampleCount)
                }
                let copyStatus = chunkBuf.withUnsafeMutableBytes { raw -> OSStatus in
                    guard let base = raw.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
                    return CMBlockBufferCopyDataBytes(
                        blockBuffer,
                        atOffset: 0,
                        dataLength: sampleCount * MemoryLayout<Float>.size,
                        destination: base
                    )
                }
                guard copyStatus == kCMBlockBufferNoErr else { return }

                var offset = 0
                while offset < sampleCount {
                    let take = min(sampleCount - offset, windowSamples - windowFill)
                    windowBuf.replaceSubrange(windowFill..<(windowFill + take), with: chunkBuf[offset..<(offset + take)])
                    windowFill += take
                    totalSamplesProcessed += take

                    if options.detectBeats {
                        var bOff = offset
                        let bEnd = offset + take
                        var bProcessed = totalSamplesProcessed - take
                        while bOff < bEnd {
                            let bTake = min(bEnd - bOff, beatSamples - beatFill)
                            beatBuf.replaceSubrange(beatFill..<(beatFill + bTake), with: chunkBuf[bOff..<(bOff + bTake)])
                            beatFill += bTake
                            bProcessed += bTake
                            bOff += bTake
                            if beatFill == beatSamples {
                                flushBeatFrame(count: beatSamples, endSampleIndex: bProcessed)
                                beatFill = 0
                            }
                        }
                    }

                    offset += take
                    if windowFill == windowSamples {
                        flushWindow(count: windowSamples, endSampleIndex: totalSamplesProcessed)
                        windowFill = 0
                    }
                }
            }
        }

        if cancelFlag.isCancelled {
            reader.cancelReading()
            throw CancellationError()
        }

        if reader.status == .failed {
            let detail = reader.error?.localizedDescription ?? "unknown error"
            throw MCPError(message: "Audio reader failed: \(detail)")
        }

        if windowFill > 0 {
            flushWindow(count: windowFill, endSampleIndex: totalSamplesProcessed)
            windowFill = 0
        }
        if options.detectBeats, beatFill > 0 {
            flushBeatFrame(count: beatFill, endSampleIndex: totalSamplesProcessed)
            beatFill = 0
        }

        guard !windows.isEmpty, totalSamplesProcessed > 0 else {
            return Output(
                sourceStart: round3(clampedStart),
                duration: round3(span),
                sampleRate: sampleRate,
                meanDB: -120.0,
                peakDB: -120.0,
                noiseFloorDB: -120.0,
                silenceRatio: 1.0,
                speechIntervals: [],
                silenceIntervals: [
                    SilenceInterval(
                        start: round3(clampedStart),
                        end: round3(rangeEnd),
                        duration: round3(span),
                        meanDB: -120.0
                    ),
                ],
                beats: options.detectBeats ? [] : nil,
                estimatedBPM: nil,
                peaks: options.detectBeats ? [] : nil,
                envelope: options.includeEnvelope ? [] : nil
            )
        }

        let analyzedEnd = min(rangeEnd, windows.last?.end ?? rangeEnd)
        let analyzedDuration = max(1e-4, analyzedEnd - clampedStart)

        let overallRMS = Float(sqrt(max(0.0, totalEnergySum / Double(totalSamplesProcessed))))
        let meanDB = round2(toDB(overallRMS))
        let peakDB = round2(toDB(globalPeak))

        let sortedRMSDB = windows.map(\.rmsDB).sorted()
        let p10Index = min(sortedRMSDB.count - 1, max(0, Int(Double(sortedRMSDB.count - 1) * 0.10)))
        let noiseFloorDB = round2(sortedRMSDB[p10Index])

        let (speechIntervals, silenceIntervals, totalSilence) = classifyIntervals(
            windows: windows,
            silenceThresholdDB: options.silenceThresholdDB,
            minSilenceDuration: options.minSilenceDuration,
            minSpeechDuration: options.minSpeechDuration
        )
        let silenceRatio = round3(min(1.0, max(0.0, totalSilence / analyzedDuration)))

        var beats: [Double]? = nil
        var estimatedBPM: Double? = nil
        var peaks: [PeakEvent]? = nil
        if options.detectBeats {
            let detected = detectBeatsAndPeaks(
                frames: beatFrames,
                silenceThresholdDB: options.silenceThresholdDB,
                noiseFloorDB: noiseFloorDB
            )
            beats = detected.beats
            estimatedBPM = detected.bpm
            peaks = detected.peaks
        }

        let envelope: [EnvelopePoint]? = options.includeEnvelope
            ? buildEnvelope(windows: windows, maxPoints: 400)
            : nil

        return Output(
            sourceStart: round3(clampedStart),
            duration: round3(analyzedDuration),
            sampleRate: sampleRate,
            meanDB: meanDB,
            peakDB: peakDB,
            noiseFloorDB: noiseFloorDB,
            silenceRatio: silenceRatio,
            speechIntervals: speechIntervals,
            silenceIntervals: silenceIntervals,
            beats: beats,
            estimatedBPM: estimatedBPM,
            peaks: peaks,
            envelope: envelope
        )
    }

    // MARK: - Speech / Silence Classification

    private static func classifyIntervals(
        windows: [WindowStats],
        silenceThresholdDB: Double,
        minSilenceDuration: Double,
        minSpeechDuration: Double
    ) -> ([SpeechInterval], [SilenceInterval], Double) {
        guard !windows.isEmpty else { return ([], [], 0) }

        var runs: [RawRun] = []
        var currentSpeech = windows[0].rmsDB >= silenceThresholdDB
        var runStart = 0
        for i in 1..<windows.count {
            let sp = windows[i].rmsDB >= silenceThresholdDB
            if sp != currentSpeech {
                runs.append(RawRun(isSpeech: currentSpeech, startIdx: runStart, endIdx: i))
                currentSpeech = sp
                runStart = i
            }
        }
        runs.append(RawRun(isSpeech: currentSpeech, startIdx: runStart, endIdx: windows.count))

        func runDuration(_ r: RawRun) -> Double {
            windows[r.endIdx - 1].end - windows[r.startIdx].start
        }

        func mergeAdjacent(_ input: [RawRun]) -> [RawRun] {
            var merged: [RawRun] = []
            merged.reserveCapacity(input.count)
            for r in input {
                if let last = merged.last, last.isSpeech == r.isSpeech {
                    merged[merged.count - 1].endIdx = r.endIdx
                } else {
                    merged.append(r)
                }
            }
            return merged
        }

        // 1. Absorb brief silent gaps between two speech segments into speech.
        if runs.count >= 3 {
            for i in 1..<(runs.count - 1) {
                if !runs[i].isSpeech && runs[i - 1].isSpeech && runs[i + 1].isSpeech {
                    if runDuration(runs[i]) < minSilenceDuration {
                        runs[i].isSpeech = true
                    }
                }
            }
            runs = mergeAdjacent(runs)
        }

        // 2. Absorb brief speech blips shorter than minSpeechDuration into surrounding silence.
        for i in runs.indices where runs[i].isSpeech {
            if runDuration(runs[i]) < minSpeechDuration {
                runs[i].isSpeech = false
            }
        }
        runs = mergeAdjacent(runs)

        // 3. Build typed intervals with exact energy-averaged meanDB and max peakDB.
        var speech: [SpeechInterval] = []
        var silence: [SilenceInterval] = []
        var totalSilence = 0.0

        for r in runs {
            let start = windows[r.startIdx].start
            let end = windows[r.endIdx - 1].end
            let dur = end - start
            guard dur > 1e-6 else { continue }

            var energySum = 0.0
            var sampleSum = 0
            var maxPeak = -120.0
            for idx in r.startIdx..<r.endIdx {
                let w = windows[idx]
                energySum += Double(w.rms) * Double(w.rms) * Double(w.sampleCount)
                sampleSum += w.sampleCount
                if w.peakDB > maxPeak { maxPeak = w.peakDB }
            }
            let rms = sampleSum > 0 ? Float(sqrt(max(0.0, energySum / Double(sampleSum)))) : 0
            let meanDB = round2(toDB(rms))

            if r.isSpeech {
                speech.append(SpeechInterval(
                    start: round3(start),
                    end: round3(end),
                    duration: round3(dur),
                    meanDB: meanDB,
                    peakDB: round2(maxPeak)
                ))
            } else {
                totalSilence += dur
                silence.append(SilenceInterval(
                    start: round3(start),
                    end: round3(end),
                    duration: round3(dur),
                    meanDB: meanDB
                ))
            }
        }

        return (speech, silence, totalSilence)
    }

    // MARK: - Beats / Onsets & Peaks

    private static func detectBeatsAndPeaks(
        frames: [BeatFrame],
        silenceThresholdDB: Double,
        noiseFloorDB: Double
    ) -> (beats: [Double], bpm: Double?, peaks: [PeakEvent]) {
        guard frames.count >= 3 else { return ([], nil, []) }

        let n = frames.count
        var flux = [Double](repeating: 0, count: n)
        for i in 1..<n {
            flux[i] = max(0.0, frames[i].energy - frames[i - 1].energy)
        }

        // Prefix sum for O(N) ~0.5s moving average (25 frames at 50 Hz).
        var prefix = [Double](repeating: 0, count: n + 1)
        for i in 0..<n {
            prefix[i + 1] = prefix[i] + flux[i]
        }

        let halfWin = 12
        let eps = 1e-6
        let minLoudnessDB = max(silenceThresholdDB, noiseFloorDB + 6.0)
        let minInterOnset = 0.25

        var rawBeats: [(time: Double, flux: Double)] = []
        for i in 1..<(n - 1) {
            let f = flux[i]
            guard f > 0, f >= flux[i - 1], f > flux[i + 1] else { continue }
            let lo = max(0, i - halfWin)
            let hi = min(n, i + halfWin + 1)
            let localMean = (prefix[hi] - prefix[lo]) / Double(max(1, hi - lo))
            guard f > localMean * 1.5 + eps else { continue }
            let loudness = max(frames[i].rmsDB, frames[i].peakDB - 6.0)
            guard loudness >= minLoudnessDB else { continue }

            let t = frames[i].time
            if let last = rawBeats.last {
                if t - last.time >= minInterOnset {
                    rawBeats.append((t, f))
                } else if t - last.time < 0.08 && f > last.flux {
                    rawBeats[rawBeats.count - 1] = (t, f)
                }
            } else {
                rawBeats.append((t, f))
            }
        }

        let beats = rawBeats.map { round3($0.time) }
        let bpm = estimateBPM(from: rawBeats.map(\.time))

        // Top loudness peak events (local maxima spaced by >= 0.20s, capped at 200 strongest).
        var peakCandidates: [PeakEvent] = []
        var lastPeakTime = -Double.greatestFiniteMagnitude
        for i in 1..<(n - 1) {
            let p = frames[i].peakDB
            guard p >= minLoudnessDB, p >= frames[i - 1].peakDB, p > frames[i + 1].peakDB else { continue }
            let t = frames[i].time
            if t - lastPeakTime >= 0.20 {
                peakCandidates.append(PeakEvent(time: round3(t), db: round2(p)))
                lastPeakTime = t
            } else if let prev = peakCandidates.last, p > prev.db {
                peakCandidates[peakCandidates.count - 1] = PeakEvent(time: round3(t), db: round2(p))
                lastPeakTime = t
            }
        }
        let peaks: [PeakEvent]
        if peakCandidates.count > 200 {
            peaks = peakCandidates
                .sorted { $0.db > $1.db }
                .prefix(200)
                .sorted { $0.time < $1.time }
        } else {
            peaks = peakCandidates
        }

        return (beats, bpm, peaks)
    }

    private static func estimateBPM(from beatTimes: [Double]) -> Double? {
        guard beatTimes.count >= 4 else { return nil }
        var folded: [Double] = []
        folded.reserveCapacity(beatTimes.count - 1)
        for i in 1..<beatTimes.count {
            let dt = beatTimes[i] - beatTimes[i - 1]
            guard dt >= 0.25, dt <= 2.0 else { continue }
            var bpm = 60.0 / dt
            while bpm < 60.0 { bpm *= 2.0 }
            while bpm > 180.0 { bpm /= 2.0 }
            folded.append(bpm)
        }
        guard folded.count >= 3 else { return nil }

        // 2-BPM histogram over [60, 180] with triangular neighbor weighting.
        let binCount = 61
        var hist = [Double](repeating: 0, count: binCount)
        for b in folded {
            let idx = min(binCount - 1, max(0, Int(((b - 60.0) / 2.0).rounded())))
            hist[idx] += 1.0
            if idx > 0 { hist[idx - 1] += 0.5 }
            if idx + 1 < binCount { hist[idx + 1] += 0.5 }
        }
        var bestBin = 0
        var bestWeight = 0.0
        for i in 0..<binCount where hist[i] > bestWeight {
            bestWeight = hist[i]
            bestBin = i
        }
        let modeCenter = 60.0 + Double(bestBin) * 2.0
        let cluster = folded.filter { abs($0 - modeCenter) <= 6.0 }.sorted()
        guard cluster.count >= max(3, Int(Double(folded.count) * 0.25)) else { return nil }

        let mid = cluster.count / 2
        let median = cluster.count.isMultiple(of: 2)
            ? 0.5 * (cluster[mid - 1] + cluster[mid])
            : cluster[mid]
        return (median * 10.0).rounded() / 10.0
    }

    // MARK: - Envelope Downsampling

    private static func buildEnvelope(windows: [WindowStats], maxPoints: Int) -> [EnvelopePoint] {
        guard !windows.isEmpty else { return [] }
        if windows.count <= maxPoints {
            return windows.map {
                EnvelopePoint(time: round3($0.start), rmsDB: round2($0.rmsDB), peakDB: round2($0.peakDB))
            }
        }
        var result: [EnvelopePoint] = []
        result.reserveCapacity(maxPoints)
        for i in 0..<maxPoints {
            let lo = i * windows.count / maxPoints
            let hi = max(lo + 1, (i + 1) * windows.count / maxPoints)
            var energySum = 0.0
            var sampleSum = 0
            var maxPeak = -120.0
            for j in lo..<min(hi, windows.count) {
                let w = windows[j]
                energySum += Double(w.rms) * Double(w.rms) * Double(w.sampleCount)
                sampleSum += w.sampleCount
                if w.peakDB > maxPeak { maxPeak = w.peakDB }
            }
            let rms = sampleSum > 0 ? Float(sqrt(max(0.0, energySum / Double(sampleSum)))) : 0
            result.append(EnvelopePoint(
                time: round3(windows[lo].start),
                rmsDB: round2(toDB(rms)),
                peakDB: round2(maxPeak)
            ))
        }
        return result
    }

    // MARK: - Math Helpers

    private static func toDB(_ amplitude: Float) -> Double {
        guard amplitude.isFinite, amplitude > 1e-6 else { return -120.0 }
        return max(-120.0, 20.0 * log10(Double(amplitude)))
    }

    private static func round2(_ v: Double) -> Double {
        (v * 100.0).rounded() / 100.0
    }

    private static func round3(_ v: Double) -> Double {
        (v * 1000.0).rounded() / 1000.0
    }
}
