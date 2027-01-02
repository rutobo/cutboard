import AVFoundation
import CoreGraphics

/// Audio linked to a clip. Stored in clip coordinates:
/// `zero` is the timestamp in the audio file that plays at clip time 0.
/// On left-edge trim or razor cut, shifting `zero` keeps audio in sync with video.
struct LinkedAudio: Equatable {
    let asset: AVURLAsset
    let url: URL
    var zero: Double
    /// Audible range of the audio file (in file seconds).
    var rangeStart: Double
    var rangeEnd: Double

    func shifted(by t: Double) -> LinkedAudio {
        var copy = self
        copy.zero += t
        return copy
    }
}

/// Audio amplitude peaks for waveform rendering. Computed once per file
/// in the background (AVAssetReader, 8 kHz mono) and cached so slices of the
/// same file and detached audio share the same peaks.
@MainActor
final class WaveformCache {
    static let shared = WaveformCache()
    /// Peaks per second.
    nonisolated static let rate: Double = 20

    private var peaks: [URL: [Float]] = [:]
    private var waiting: [URL: [() -> Void]] = [:]
    private var generation: UInt64 = 0
    /// Dedicated bounded queue outside the Swift cooperative pool:
    /// blocking `AVAssetReaderOutput.copyNextSampleBuffer()` must not starve
    /// async/await threads, or importing dozens of files will stall.
    private let workQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "app.cutboard.waveform"
        q.maxConcurrentOperationCount = 2
        q.qualityOfService = .utility
        return q
    }()

    func peaks(for url: URL) -> [Float]? { peaks[url.standardizedFileURL] }

    func clearMemoryCache() {
        peaks.removeAll()
    }

    func invalidate(urls: [URL]) {
        for url in urls {
            peaks.removeValue(forKey: url.standardizedFileURL)
        }
    }

    func cancelPending() {
        generation &+= 1
        workQueue.cancelAllOperations()
        waiting.removeAll()
    }

    /// Compute peaks (if not yet cached) and invoke `done` when ready.
    func request(_ url: URL, then done: @escaping () -> Void) {
        let key = url.standardizedFileURL
        if peaks[key] != nil { done(); return }
        if waiting[key] != nil { waiting[key]?.append(done); return }
        waiting[key] = [done]
        let gen = generation
        let op = BlockOperation()
        op.addExecutionBlock { [weak self, weak op] in
            if op?.isCancelled ?? true { return }
            let result: [Float]?
            if let cached = MediaCache.shared.loadWaveform(for: key) {
                result = cached
            } else {
                let computed = WaveformCache.computeSync(key, isCancelled: { op?.isCancelled ?? true })
                if op?.isCancelled ?? true { return }
                if let computed {
                    MediaCache.shared.saveWaveform(computed, for: key)
                }
                result = computed
            }
            if op?.isCancelled ?? true { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.generation == gen else { return }
                    self.peaks[key] = result ?? []
                    let callbacks = self.waiting.removeValue(forKey: key) ?? []
                    callbacks.forEach { $0() }
                }
            }
        }
        workQueue.addOperation(op)
    }

    nonisolated static func computeSync(_ url: URL, isCancelled: () -> Bool = { false }) -> [Float]? {
        if isCancelled() { return nil }
        final class TrackBox: @unchecked Sendable {
            var track: AVAssetTrack?
        }
        let asset = AVURLAsset(url: url)
        let sem = DispatchSemaphore(value: 0)
        let trackBox = TrackBox()
        asset.loadTracks(withMediaType: .audio) { tracks, _ in
            trackBox.track = tracks?.first
            sem.signal()
        }
        if sem.wait(timeout: .now() + 15) == .timedOut {
            asset.cancelLoading()
            return nil
        }
        if isCancelled() {
            asset.cancelLoading()
            return nil
        }
        guard let track = trackBox.track,
              let reader = try? AVAssetReader(asset: asset) else { return nil }
        let sampleRate = 8000.0
        let output = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }

        let bucket = Int(sampleRate / rate)
        var result: [Float] = []
        var count = 0
        var peak: Int32 = 0
        while let buffer = output.copyNextSampleBuffer() {
            if isCancelled() {
                reader.cancelReading()
                return nil
            }
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            var samples = [Int16](repeating: 0, count: length / 2)
            samples.withUnsafeMutableBytes { raw in
                _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
            }
            for s in samples {
                let a = abs(Int32(s))
                if a > peak { peak = a }
                count += 1
                if count == bucket {
                    result.append(Float(peak) / 32768)
                    peak = 0
                    count = 0
                }
            }
        }
        if count > 0 { result.append(Float(peak) / 32768) }
        return reader.status == .failed ? nil : result
    }

    /// Waveform contour (mirrored around the vertical center of `rect`) for the clip range `local`
    /// (clip seconds), where clip time 0 corresponds to `zero` seconds in the audio file.
    static func path(peaks: [Float], zero: Double, local: ClosedRange<Double>, in rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        guard !peaks.isEmpty, rect.height > 0 else { return path }
        let step = 1.0 / 10.0 // 10 points per second — visually smooth and cheap to draw
        let mid = rect.midY, amp = rect.height / 2 * 0.92
        var top: [CGPoint] = []
        var t = local.lowerBound
        while t <= local.upperBound + 1e-6 {
            let i = Int((zero + t) * rate)
            var p: Float = 0
            // Peaks may end before the clip (audio track shorter than video) — treat as silence.
            let lo = max(i, 0), hi = min(i + 2, peaks.count)
            if lo < hi { for j in lo..<hi { p = max(p, peaks[j]) } }
            let h = CGFloat(pow(min(p * 1.15, 1), 0.7)) * amp // gently boost quiet passages
            top.append(CGPoint(x: rect.minX + Timeline.width(forSeconds: t - local.lowerBound), y: mid - max(h, 0.5)))
            t += step
        }
        guard let first = top.first, let last = top.last else { return path }
        path.move(to: CGPoint(x: first.x, y: mid))
        top.forEach { path.addLine(to: $0) }
        path.addLine(to: CGPoint(x: last.x, y: mid))
        for p in top.reversed() { path.addLine(to: CGPoint(x: p.x, y: 2 * mid - p.y)) }
        path.closeSubpath()
        return path
    }
}
