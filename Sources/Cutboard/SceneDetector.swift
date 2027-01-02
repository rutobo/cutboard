import Accelerate
import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

/// Native single-pass video scene-boundary and visual defect detector
/// powered by AVFoundation + Accelerate (`vDSP`).
/// Detects hard cuts, black frames, blurry segments (Laplacian variance),
/// and shaky camera segments (projection cross-correlation acceleration).
enum SceneDetector {
    struct CutEvent: Sendable {
        let time: Double
        let score: Double
    }

    struct DefectSpan: Sendable {
        let start: Double
        let end: Double
        let duration: Double
        let metric: Double
    }

    struct SceneInfo: Sendable {
        let index: Int
        let start: Double
        let end: Double
        let duration: Double
        let cutScore: Double?
        let meanLuma: Double
        let sharpness: Double
        let stability: Double
        let defects: [String]
    }

    struct Options: Sendable {
        var start: Double = 0
        var duration: Double? = nil
        var sampleFPS: Double = 4.0
        var threshold: Double = 0.35
        var minSceneDuration: Double = 0.5
        var detectDefects: Bool = true
        var blackLumaThreshold: Double = 0.06
        var blurThreshold: Double = 15.0
        var shakeThreshold: Double = 0.35
    }

    struct Output: Sendable {
        let sourceStart: Double
        let duration: Double
        let sampleFPS: Double
        let sampledFrames: Int
        let scenes: [SceneInfo]
        let cuts: [CutEvent]
        let blackFrames: [DefectSpan]
        let blurrySegments: [DefectSpan]
        let shakySegments: [DefectSpan]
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
        let videoTrack: AVAssetTrack
    }

    private struct FrameSample {
        let time: Double
        let meanLuma: Double
        let lumaStd: Double
        let sharpness: Double
        let cutScore: Double
        let dx: Double
        let dy: Double
        var isCut: Bool = false
        var shakeScore: Double = 0
    }

    /// Dedicated queue outside Swift's cooperative thread pool for blocking `AVAssetReader` decoding.
    private static let workQueue = DispatchQueue(
        label: "app.cutboard.scene-detector",
        qos: .userInitiated
    )

    static func detect(url: URL, options: Options = Options()) async throws -> Output {
        let asset = AVURLAsset(
            url: url,
            options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]
        )
        let rawDuration = try await asset.load(.duration)
        let fileDuration = CMTimeGetSeconds(rawDuration)
        guard fileDuration.isFinite, fileDuration > 0 else {
            throw MCPError(message: "Video source has zero or unknown duration.")
        }

        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = tracks.first else {
            throw MCPError(message: "Source has no video track.")
        }

        let naturalSize = try await videoTrack.load(.naturalSize)
        let natW = abs(Double(naturalSize.width))
        let natH = abs(Double(naturalSize.height))
        let aspect = (natW > 0 && natH > 0) ? (natW / natH) : (16.0 / 9.0)
        let targetW = 160
        let rawH = Int((Double(targetW) / aspect).rounded())
        let targetH = max(32, min(160, rawH & ~1))

        let clampedStart = max(0.0, min(options.start, fileDuration))
        let maxSpan = max(0.0, fileDuration - clampedStart)
        guard maxSpan > 1e-4 else {
            throw MCPError(
                message: "Requested video range starts at or beyond the end of the file (duration: \(round3(fileDuration))s)."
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
        normalized.sampleFPS = min(max(options.sampleFPS, 1.0), 15.0)
        normalized.threshold = min(max(options.threshold, 0.05), 0.95)
        normalized.minSceneDuration = min(max(options.minSceneDuration, 0.1), 30.0)
        normalized.blackLumaThreshold = min(max(options.blackLumaThreshold, 0.01), 0.25)
        normalized.blurThreshold = min(max(options.blurThreshold, 1.0), 200.0)
        normalized.shakeThreshold = min(max(options.shakeThreshold, 0.05), 2.0)

        try Task.checkCancellation()
        let inputs = ReaderInputs(asset: asset, videoTrack: videoTrack)
        let cancelFlag = CancellationFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                workQueue.async {
                    do {
                        if cancelFlag.isCancelled { throw CancellationError() }
                        let result = try detectSync(
                            inputs: inputs,
                            targetW: targetW,
                            targetH: targetH,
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

    // MARK: - Synchronous Single-Pass Decode & Analysis

    private static func detectSync(
        inputs: ReaderInputs,
        targetW: Int,
        targetH: Int,
        clampedStart: Double,
        span: Double,
        options: Options,
        cancelFlag: CancellationFlag
    ) throws -> Output {
        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: inputs.asset)
        } catch {
            throw MCPError(message: "Failed to create video reader: \(error.localizedDescription)")
        }

        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: clampedStart, preferredTimescale: 600),
            duration: CMTime(seconds: span, preferredTimescale: 600)
        )

        let outputSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: targetW,
            kCVPixelBufferHeightKey as String: targetH,
        ]
        let output = AVAssetReaderTrackOutput(
            track: inputs.videoTrack,
            outputSettings: outputSettings
        )
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw MCPError(message: "Failed to attach video reader output.")
        }
        reader.add(output)
        guard reader.startReading() else {
            let detail = reader.error?.localizedDescription ?? "unknown error"
            throw MCPError(message: "Failed to start video reader: \(detail)")
        }

        let rangeEnd = clampedStart + span
        let minStep = 1.0 / options.sampleFPS
        var nextSampleTime = clampedStart

        var samples: [FrameSample] = []
        samples.reserveCapacity(max(8, Int(span * options.sampleFPS) + 4))

        // Reusable frame scratch buffers (allocated on demand when dimensions change).
        var bufW = 0
        var bufH = 0
        var curLuma: [Float] = []
        var prevLuma: [Float] = []
        var diffLuma: [Float] = []
        var lapBuf: [Float] = []
        var curHist = [Float](repeating: 0, count: 48)
        var prevHist = [Float](repeating: 0, count: 48)
        var histDiffBuf = [Float](repeating: 0, count: 48)
        var curRowProj: [Float] = []
        var prevRowProj: [Float] = []
        var curColProj: [Float] = []
        var prevColProj: [Float] = []
        var hasPrev = false

        let lapKernel: [Float] = [
            0, 1, 0,
            1, -4, 1,
            0, 1, 0,
        ]

        while let sampleBuffer = output.copyNextSampleBuffer() {
            if cancelFlag.isCancelled {
                reader.cancelReading()
                throw CancellationError()
            }
            autoreleasepool {
                let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
                guard pts.isFinite else { return }
                if pts < clampedStart - 0.005 || pts > rangeEnd + 0.005 { return }
                if pts < nextSampleTime - 0.001 { return }
                while nextSampleTime <= pts + 0.001 {
                    nextSampleTime += minStep
                }

                guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
                CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
                defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

                let w = CVPixelBufferGetWidth(pixelBuffer)
                let h = CVPixelBufferGetHeight(pixelBuffer)
                let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
                guard w >= 4, h >= 4, let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }

                let pixelCount = w * h
                if w != bufW || h != bufH {
                    bufW = w
                    bufH = h
                    curLuma = [Float](repeating: 0, count: pixelCount)
                    prevLuma = [Float](repeating: 0, count: pixelCount)
                    diffLuma = [Float](repeating: 0, count: pixelCount)
                    lapBuf = [Float](repeating: 0, count: pixelCount)
                    curRowProj = [Float](repeating: 0, count: h)
                    prevRowProj = [Float](repeating: 0, count: h)
                    curColProj = [Float](repeating: 0, count: w)
                    prevColProj = [Float](repeating: 0, count: w)
                    hasPrev = false
                }

                // Reset histogram & projections.
                for i in 0..<48 { curHist[i] = 0 }
                for i in 0..<w { curColProj[i] = 0 }

                let inv255: Float = 1.0 / 255.0
                let invW = 1.0 / Float(w)
                let invH = 1.0 / Float(h)
                var invPixels = 1.0 / Float(pixelCount)

                // Single pass over BGRA pixels: luma plane + 3x16 color histogram + row/col projections.
                curLuma.withUnsafeMutableBufferPointer { lumaPtr in
                    guard let lBase = lumaPtr.baseAddress else { return }
                    for y in 0..<h {
                        let rowPtr = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt8.self)
                        let rowOffset = y * w
                        var rowSum: Float = 0
                        for x in 0..<w {
                            let off = x &* 4
                            let b = rowPtr[off]
                            let g = rowPtr[off &+ 1]
                            let r = rowPtr[off &+ 2]
                            curHist[Int(b >> 4)] += 1
                            curHist[16 + Int(g >> 4)] += 1
                            curHist[32 + Int(r >> 4)] += 1

                            let lum = (0.299 * Float(r) + 0.587 * Float(g) + 0.114 * Float(b)) * inv255
                            lBase[rowOffset &+ x] = lum
                            rowSum += lum
                            curColProj[x] += lum
                        }
                        curRowProj[y] = rowSum * invW
                    }
                }

                var invHVar = invH
                vDSP_vsmul(curColProj, 1, &invHVar, &curColProj, 1, vDSP_Length(w))
                vDSP_vsmul(curHist, 1, &invPixels, &curHist, 1, 48)

                var meanLumaF: Float = 0
                var meanSqF: Float = 0
                vDSP_meanv(curLuma, 1, &meanLumaF, vDSP_Length(pixelCount))
                vDSP_measqv(curLuma, 1, &meanSqF, vDSP_Length(pixelCount))
                let meanLuma = Double(meanLumaF)
                let lumaStd = sqrt(max(0.0, Double(meanSqF) - meanLuma * meanLuma))

                // Sharpness via 3x3 Laplacian variance on interior pixels.
                var sharpness = 0.0
                if options.detectDefects {
                    vDSP_f3x3(curLuma, vDSP_Length(h), vDSP_Length(w), lapKernel, &lapBuf)
                    var sumLap = 0.0
                    var sumSqLap = 0.0
                    let innerW = vDSP_Length(w - 2)
                    lapBuf.withUnsafeBufferPointer { ptr in
                        guard let lapBase = ptr.baseAddress else { return }
                        for y in 1..<(h - 1) {
                            let rowStart = lapBase.advanced(by: y * w + 1)
                            var rSum: Float = 0
                            var rSq: Float = 0
                            vDSP_sve(rowStart, 1, &rSum, innerW)
                            vDSP_svesq(rowStart, 1, &rSq, innerW)
                            sumLap += Double(rSum)
                            sumSqLap += Double(rSq)
                        }
                    }
                    let innerCount = Double((w - 2) * (h - 2))
                    if innerCount > 0 {
                        let m = sumLap / innerCount
                        let variance = max(0.0, (sumSqLap / innerCount) - m * m)
                        sharpness = variance * (255.0 * 255.0)
                    }
                }

                // Cut score and 1D translation against previous sampled frame.
                var cutScore = 0.0
                var dx = 0.0
                var dy = 0.0
                if hasPrev {
                    vDSP_vsub(prevHist, 1, curHist, 1, &histDiffBuf, 1, 48)
                    vDSP_vabs(histDiffBuf, 1, &histDiffBuf, 1, 48)
                    var histL1: Float = 0
                    vDSP_sve(histDiffBuf, 1, &histL1, 48)
                    let histDiff = Double(histL1) / 6.0

                    vDSP_vsub(prevLuma, 1, curLuma, 1, &diffLuma, 1, vDSP_Length(pixelCount))
                    vDSP_vabs(diffLuma, 1, &diffLuma, 1, vDSP_Length(pixelCount))
                    var madF: Float = 0
                    vDSP_meanv(diffLuma, 1, &madF, vDSP_Length(pixelCount))
                    let lumaMAD = Double(madF)

                    cutScore = min(1.0, max(0.0, 0.65 * histDiff + 0.35 * lumaMAD))

                    if options.detectDefects && lumaStd >= 0.02 && lumaMAD >= 0.005 {
                        dx = estimateShift1D(prev: prevColProj, cur: curColProj, maxLag: 8)
                        dy = estimateShift1D(prev: prevRowProj, cur: curRowProj, maxLag: 8)
                    }
                }

                let clampedTime = min(rangeEnd, max(clampedStart, pts))
                samples.append(FrameSample(
                    time: clampedTime,
                    meanLuma: meanLuma,
                    lumaStd: lumaStd,
                    sharpness: sharpness,
                    cutScore: cutScore,
                    dx: dx,
                    dy: dy
                ))

                swap(&curLuma, &prevLuma)
                swap(&curHist, &prevHist)
                swap(&curRowProj, &prevRowProj)
                swap(&curColProj, &prevColProj)
                hasPrev = true
            }
        }

        if cancelFlag.isCancelled {
            reader.cancelReading()
            throw CancellationError()
        }

        if reader.status == .failed {
            let detail = reader.error?.localizedDescription ?? "unknown error"
            throw MCPError(message: "Video reader failed: \(detail)")
        }

        guard !samples.isEmpty else {
            return Output(
                sourceStart: round3(clampedStart),
                duration: round3(span),
                sampleFPS: round2(options.sampleFPS),
                sampledFrames: 0,
                scenes: [
                    SceneInfo(
                        index: 0,
                        start: round3(clampedStart),
                        end: round3(rangeEnd),
                        duration: round3(span),
                        cutScore: nil,
                        meanLuma: 0,
                        sharpness: 0,
                        stability: 1.0,
                        defects: []
                    ),
                ],
                cuts: [],
                blackFrames: [],
                blurrySegments: [],
                shakySegments: []
            )
        }

        // 1. Detect shot boundaries (cuts) with adjacent non-maximum suppression.
        var cuts: [CutEvent] = []
        var lastCutTime = clampedStart
        if samples.count >= 2 {
            for i in 1..<samples.count {
                let s = samples[i]
                guard s.cutScore >= options.threshold else { continue }
                // Suppress non-peak frame in a 2-frame transition.
                if i + 1 < samples.count,
                   samples[i + 1].cutScore > s.cutScore,
                   (samples[i + 1].time - s.time) <= minStep * 1.5 {
                    continue
                }
                guard s.time - lastCutTime >= options.minSceneDuration else { continue }
                guard s.time > clampedStart + 1e-3 && s.time < rangeEnd - 1e-3 else { continue }
                samples[i].isCut = true
                lastCutTime = s.time
                cuts.append(CutEvent(time: round3(s.time), score: round3(s.cutScore)))
            }
        }

        // 2. Compute camera shake acceleration (reset across cuts so cuts never register as shake).
        let normScale = 20.0 / Double(max(bufW, bufH, 1))
        if options.detectDefects && samples.count >= 2 {
            var hasPrevMotion = false
            var prevDx = 0.0
            var prevDy = 0.0
            for i in 1..<samples.count {
                if samples[i].isCut || samples[i - 1].isCut {
                    hasPrevMotion = false
                    samples[i].shakeScore = 0
                    continue
                }
                let dx = samples[i].dx
                let dy = samples[i].dy
                if hasPrevMotion {
                    samples[i].shakeScore = hypot(dx - prevDx, dy - prevDy) * normScale
                } else {
                    samples[i].shakeScore = 0
                }
                prevDx = dx
                prevDy = dy
                hasPrevMotion = true
            }
        }

        // 3. Group defect spans.
        var blackFrames: [DefectSpan] = []
        var blurrySegments: [DefectSpan] = []
        var shakySegments: [DefectSpan] = []

        if options.detectDefects {
            let isBlack: (FrameSample) -> Bool = { s in
                s.meanLuma <= options.blackLumaThreshold && s.lumaStd <= 0.05
            }

            blackFrames = groupDefects(
                samples: samples,
                rangeEnd: rangeEnd,
                frameStep: minStep,
                minRunCount: 1,
                predicate: { _, s in isBlack(s) },
                metric: { run in
                    let avg = run.reduce(0.0) { $0 + $1.meanLuma } / Double(run.count)
                    return round3(avg)
                }
            )

            blurrySegments = groupDefects(
                samples: samples,
                rangeEnd: rangeEnd,
                frameStep: minStep,
                minRunCount: 1,
                predicate: { _, s in !isBlack(s) && !s.isCut && s.sharpness < options.blurThreshold },
                metric: { run in
                    let minSharp = run.map(\.sharpness).min() ?? 0
                    return round2(minSharp)
                }
            )

            shakySegments = groupDefects(
                samples: samples,
                rangeEnd: rangeEnd,
                frameStep: minStep,
                minRunCount: 2,
                predicate: { _, s in !s.isCut && s.shakeScore >= options.shakeThreshold },
                metric: { run in
                    let maxShake = run.map(\.shakeScore).max() ?? 0
                    return round3(maxShake)
                }
            )
        }

        // 4. Aggregate scenes partitioned by cut timestamps.
        var boundaries: [Double] = [clampedStart]
        boundaries.reserveCapacity(cuts.count + 2)
        for c in cuts {
            boundaries.append(c.time)
        }
        boundaries.append(rangeEnd)

        var scenes: [SceneInfo] = []
        scenes.reserveCapacity(boundaries.count - 1)
        for idx in 0..<(boundaries.count - 1) {
            let sStart = boundaries[idx]
            let sEnd = boundaries[idx + 1]
            let isLast = (idx == boundaries.count - 2)
            let sceneSamples = samples.filter { s in
                if isLast {
                    return s.time >= sStart - 1e-4 && s.time <= sEnd + 1e-4
                }
                return s.time >= sStart - 1e-4 && s.time < sEnd - 1e-4
            }

            let meanLuma: Double
            let meanSharpness: Double
            let stability: Double
            if !sceneSamples.isEmpty {
                meanLuma = round3(sceneSamples.reduce(0.0) { $0 + $1.meanLuma } / Double(sceneSamples.count))
                meanSharpness = round2(sceneSamples.reduce(0.0) { $0 + $1.sharpness } / Double(sceneSamples.count))
                let shakeSamples = sceneSamples.filter { !$0.isCut }
                let meanShake = shakeSamples.isEmpty
                    ? 0.0
                    : shakeSamples.reduce(0.0) { $0 + $1.shakeScore } / Double(shakeSamples.count)
                stability = round3(max(0.0, min(1.0, 1.0 - meanShake)))
            } else {
                meanLuma = 0
                meanSharpness = 0
                stability = 1.0
            }

            var tags: [String] = []
            if blackFrames.contains(where: { $0.end > sStart + 1e-4 && $0.start < sEnd - 1e-4 }) {
                tags.append("black")
            }
            if blurrySegments.contains(where: { $0.end > sStart + 1e-4 && $0.start < sEnd - 1e-4 }) {
                tags.append("blurry")
            }
            if shakySegments.contains(where: { $0.end > sStart + 1e-4 && $0.start < sEnd - 1e-4 }) {
                tags.append("shaky")
            }

            scenes.append(SceneInfo(
                index: idx,
                start: round3(sStart),
                end: round3(sEnd),
                duration: round3(max(0, sEnd - sStart)),
                cutScore: idx == 0 ? nil : cuts[idx - 1].score,
                meanLuma: meanLuma,
                sharpness: meanSharpness,
                stability: stability,
                defects: tags
            ))
        }

        return Output(
            sourceStart: round3(clampedStart),
            duration: round3(span),
            sampleFPS: round2(options.sampleFPS),
            sampledFrames: samples.count,
            scenes: scenes,
            cuts: cuts,
            blackFrames: blackFrames,
            blurrySegments: blurrySegments,
            shakySegments: shakySegments
        )
    }

    // MARK: - 1D Shift Estimation & Defect Grouping

    /// Estimates 1D translation shift `d` in `[-maxLag, maxLag]` that aligns `prev` onto `cur`
    /// using mean-centered SAD with parabolic sub-pixel refinement.
    private static func estimateShift1D(prev: [Float], cur: [Float], maxLag: Int) -> Double {
        let n = min(prev.count, cur.count)
        guard n > maxLag * 2 + 4 else { return 0 }

        var prevMean: Float = 0
        var curMean: Float = 0
        vDSP_meanv(prev, 1, &prevMean, vDSP_Length(n))
        vDSP_meanv(cur, 1, &curMean, vDSP_Length(n))

        // Require meaningful 1D variation in both projections to avoid flat/diagonal false shifts.
        var prevDev: Float = 0
        var curDev: Float = 0
        for i in 0..<n {
            prevDev += abs(prev[i] - prevMean)
            curDev += abs(cur[i] - curMean)
        }
        guard prevDev / Float(n) >= 0.005 && curDev / Float(n) >= 0.005 else {
            return 0
        }

        let lagCount = maxLag * 2 + 1
        var costs = [Double](repeating: Double.greatestFiniteMagnitude, count: lagCount)
        var bestLag = 0
        var bestCost = Double.greatestFiniteMagnitude

        for lag in -maxLag...maxLag {
            let lo = max(0, -lag)
            let hi = min(n, n - lag)
            let count = hi - lo
            guard count > 0 else { continue }
            var sad: Float = 0
            for i in lo..<hi {
                let a = prev[i] - prevMean
                let b = cur[i + lag] - curMean
                sad += abs(a - b)
            }
            let cost = Double(sad) / Double(count)
            costs[lag + maxLag] = cost
            if cost < bestCost - 1e-6 || (abs(cost - bestCost) <= 1e-6 && abs(lag) < abs(bestLag)) {
                bestCost = cost
                bestLag = lag
            }
        }

        // Require a non-zero shift to meaningfully beat zero-shift to avoid codec-noise jumps.
        let zeroCost = costs[maxLag]
        if bestLag != 0 && (zeroCost < 0.003 || bestCost > zeroCost * 0.85) {
            return 0
        }

        // Parabolic sub-pixel refinement when interior minimum.
        var refined = Double(bestLag)
        if bestLag > -maxLag && bestLag < maxLag {
            let cPrev = costs[bestLag - 1 + maxLag]
            let cMid = costs[bestLag + maxLag]
            let cNext = costs[bestLag + 1 + maxLag]
            let denom = cPrev - 2.0 * cMid + cNext
            if denom > 1e-6 {
                let sub = max(-0.5, min(0.5, 0.5 * (cPrev - cNext) / denom))
                refined += sub
            }
        }
        return refined
    }

    private static func groupDefects(
        samples: [FrameSample],
        rangeEnd: Double,
        frameStep: Double,
        minRunCount: Int,
        predicate: (Int, FrameSample) -> Bool,
        metric: (ArraySlice<FrameSample>) -> Double
    ) -> [DefectSpan] {
        var spans: [DefectSpan] = []
        var runStart: Int? = nil

        func closeRun(endIdx: Int) {
            guard let startIdx = runStart else { return }
            runStart = nil
            let count = endIdx - startIdx + 1
            guard count >= minRunCount else { return }
            let startTime = samples[startIdx].time
            let rawEnd: Double
            if endIdx + 1 < samples.count {
                rawEnd = min(rangeEnd, samples[endIdx + 1].time)
            } else {
                rawEnd = min(rangeEnd, samples[endIdx].time + frameStep)
            }
            let endTime = max(startTime, rawEnd)
            let dur = max(endTime - startTime, min(frameStep, max(0, rangeEnd - startTime)))
            let finalEnd = min(rangeEnd, max(endTime, startTime + dur))
            spans.append(DefectSpan(
                start: round3(startTime),
                end: round3(finalEnd),
                duration: round3(max(0, finalEnd - startTime)),
                metric: metric(samples[startIdx...endIdx])
            ))
        }

        for i in samples.indices {
            if predicate(i, samples[i]) {
                if runStart == nil { runStart = i }
            } else if runStart != nil {
                closeRun(endIdx: i - 1)
            }
        }
        if runStart != nil {
            closeRun(endIdx: samples.count - 1)
        }
        return spans
    }

    // MARK: - Math Helpers

    private static func round2(_ v: Double) -> Double {
        (v * 100.0).rounded() / 100.0
    }

    private static func round3(_ v: Double) -> Double {
        (v * 1000.0).rounded() / 1000.0
    }
}
