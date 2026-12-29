import AVFoundation
import CoreGraphics

/// Звук, привязанный к клипу. Хранится в координатах клипа:
/// `zero` — какое время в аудиофайле звучит в момент 0 клипа.
/// Поэтому при подрезке левого края или razor cut достаточно сдвинуть `zero`,
/// и звук остаётся синхронным с картинкой.
struct LinkedAudio: Equatable {
    let asset: AVURLAsset
    let url: URL
    var zero: Double
    /// Отрезок аудиофайла, который вообще можно слышать (секунды файла).
    var rangeStart: Double
    var rangeEnd: Double

    func shifted(by t: Double) -> LinkedAudio {
        var copy = self
        copy.zero += t
        return copy
    }
}

/// Пики громкости аудио для отрисовки волны. Считаются один раз на файл
/// в фоне (AVAssetReader, 8 кГц моно) и кэшируются: куски одного файла и
/// отделённое аудио используют одни и те же пики.
@MainActor
final class WaveformCache {
    static let shared = WaveformCache()
    /// Пиков на секунду.
    nonisolated static let rate: Double = 20

    private var peaks: [URL: [Float]] = [:]
    private var waiting: [URL: [() -> Void]] = [:]
    /// Отдельная ограниченная очередь вне Swift cooperative pool:
    /// блокирующий `AVAssetReaderOutput.copyNextSampleBuffer()` не должен
    /// занимать потоки async/await, иначе импорт десятков файлов замирает.
    private let workQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "app.cutboard.waveform"
        q.maxConcurrentOperationCount = 2
        q.qualityOfService = .utility
        return q
    }()

    func peaks(for url: URL) -> [Float]? { peaks[url] }

    /// Посчитать пики (если ещё нет) и вызвать `done`, когда они готовы.
    func request(_ url: URL, then done: @escaping () -> Void) {
        if peaks[url] != nil { done(); return }
        if waiting[url] != nil { waiting[url]?.append(done); return }
        waiting[url] = [done]
        workQueue.addOperation { [weak self] in
            let result = WaveformCache.computeSync(url)
            DispatchQueue.main.async {
                guard let self else { return }
                self.peaks[url] = result ?? []
                let callbacks = self.waiting.removeValue(forKey: url) ?? []
                callbacks.forEach { $0() }
            }
        }
    }

    nonisolated static func computeSync(_ url: URL) -> [Float]? {
        let asset = AVURLAsset(url: url)
        let sem = DispatchSemaphore(value: 0)
        var track: AVAssetTrack?
        asset.loadTracks(withMediaType: .audio) { tracks, _ in
            track = tracks?.first
            sem.signal()
        }
        sem.wait()
        guard let track,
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

    /// Контур волны (зеркально вокруг середины `rect`) для отрезка клипа `local`
    /// (секунды клипа), где момент 0 клипа = `zero` секунд аудиофайла.
    static func path(peaks: [Float], zero: Double, local: ClosedRange<Double>, in rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        guard !peaks.isEmpty, rect.height > 0 else { return path }
        let step = 1.0 / 10.0 // 10 точек на секунду — достаточно для глаза, легко для отрисовки
        let mid = rect.midY, amp = rect.height / 2 * 0.92
        var top: [CGPoint] = []
        var t = local.lowerBound
        while t <= local.upperBound + 1e-6 {
            let i = Int((zero + t) * rate)
            var p: Float = 0
            // Пики могут кончиться раньше клипа (звуковая дорожка короче видео) — там тишина.
            let lo = max(i, 0), hi = min(i + 2, peaks.count)
            if lo < hi { for j in lo..<hi { p = max(p, peaks[j]) } }
            let h = CGFloat(pow(min(p * 1.15, 1), 0.7)) * amp // немного поднимаем тихие места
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
