import AVFoundation

/// Собирает клипы канваса в одну `AVComposition`, чтобы они играли без пауз.
/// Файлы не копируются — композиция только ссылается на отрезки.
///
/// Каждый клип лежит на своей видеодорожке в момент `start`. Если клипы пересекаются
/// по времени (стоят друг над другом на канвасе), в кадре виден **верхний** (с меньшим `order`),
/// как верхняя дорожка в классических монтажках. Звук всех клипов смешивается.
///
/// Клипы с другим разрешением или поворотом вписываются в кадр первого клипа с полями.
@MainActor
enum SequenceBuilder {
    struct Layer {
        let item: CanvasItem
        /// Начало клипа от начала композиции, секунды.
        let start: Double
        /// Положение клипа по вертикали на канвасе: меньше — выше — перекрывает остальные.
        let order: CGFloat
    }

    struct Result {
        let playerItem: AVPlayerItem
        /// Для экспорта.
        let asset: AVAsset
        let videoComposition: AVVideoComposition?
        let total: Double
        let aspect: CGFloat
    }

    private struct Segment {
        let track: AVMutableCompositionTrack
        let transform: CGAffineTransform
        let orientedRect: CGRect
        let start: Int64   // в тиках `timescale`
        let end: Int64
        let order: CGFloat
    }

    private static let timescale: CMTimeScale = 60000

    static func build(_ layers: [Layer], fps: Double) async -> Result? {
        let composition = AVMutableComposition()
        var segments: [Segment] = []

        // Упаковка непересекающихся клипов в минимальное число дорожек (interval packing):
        // последовательный таймлайн из 36–75 клипов занимает 1 видео + 1 аудиодорожку вместо 72–150,
        // что ускоряет seek и старт воспроизведения в AVPlayer с ~1.5–2.5 с до ~35–150 мс.
        var videoTracks: [(track: AVMutableCompositionTrack, end: Int64)] = []
        var audioTracks: [(track: AVMutableCompositionTrack, end: Int64)] = []

        func pickTrack(_ pool: inout [(track: AVMutableCompositionTrack, end: Int64)],
                       mediaType: AVMediaType, start: Int64) -> (index: Int, start: Int64)? {
            if let idx = pool.firstIndex(where: { $0.end <= start }) {
                return (idx, start)
            }
            // Погрешность округления границ встык (1–2 тика = <=0.03 мс) не должна плодить лишние дорожки.
            if let idx = pool.firstIndex(where: { $0.end - start <= 2 }) {
                return (idx, pool[idx].end)
            }
            guard let track = composition.addMutableTrack(
                withMediaType: mediaType, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                return nil
            }
            pool.append((track: track, end: 0))
            return (pool.count - 1, start)
        }

        var audioEnd: Int64 = 0

        for layer in layers.sorted(by: { ($0.start, $0.order) < ($1.start, $1.order) }) {
            let item = layer.item

            // Картинка — только у видеоклипов.
            if item.kind == .video,
               let source = try? await item.asset.loadTracks(withMediaType: .video).first,
               let (natural, transform) = try? await source.load(.naturalSize, .preferredTransform) {
                // Клип, начинающийся левее нуля композиции (при экспорте — левее блока Timeline), обрезаем.
                var startSec = layer.start, head = 0.0, length = item.duration
                if startSec < 0 { head = -startSec; length -= head; startSec = 0 }
                let rawStart = CMTime(seconds: startSec, preferredTimescale: timescale).value
                if length > 1e-4, let picked = pickTrack(&videoTracks, mediaType: .video, start: rawStart) {
                    let at = CMTime(value: picked.start, timescale: timescale)
                    let range = CMTimeRange(start: CMTime(seconds: item.sourceStart + head, preferredTimescale: timescale),
                                            duration: CMTime(seconds: length, preferredTimescale: timescale))
                    let videoTrack = videoTracks[picked.index].track
                    if (try? videoTrack.insertTimeRange(range, of: source, at: at)) != nil {
                        let end = at.value + range.duration.value
                        videoTracks[picked.index].end = end
                        segments.append(Segment(track: videoTrack, transform: transform,
                                                orientedRect: CGRect(origin: .zero, size: natural).applying(transform),
                                                start: at.value, end: end, order: layer.order))
                    }
                }
            }

            // Звук — привязанный к клипу (своя дорожка видео, подставленная или аудиоклип).
            // Перекрывающиеся клипы попадают на разные звуковые дорожки и звучат вместе,
            // последовательные — переиспользуют одну дорожку.
            if let link = item.audio, let audible = item.audibleRange,
               let source = try? await link.asset.loadTracks(withMediaType: .audio).first {
                var startSec = layer.start + audible.lowerBound
                var from = link.zero + audible.lowerBound
                var length = audible.upperBound - audible.lowerBound
                if startSec < 0 { from -= startSec; length += startSec; startSec = 0 }
                let rawStart = CMTime(seconds: startSec, preferredTimescale: timescale).value
                if length > 1e-4, let picked = pickTrack(&audioTracks, mediaType: .audio, start: rawStart) {
                    let at = CMTime(value: picked.start, timescale: timescale)
                    let range = CMTimeRange(start: CMTime(seconds: from, preferredTimescale: timescale),
                                            duration: CMTime(seconds: length, preferredTimescale: timescale))
                    let audioTrack = audioTracks[picked.index].track
                    if (try? audioTrack.insertTimeRange(range, of: source, at: at)) != nil {
                        let end = at.value + range.duration.value
                        audioTracks[picked.index].end = end
                        audioEnd = max(audioEnd, end)
                    }
                }
            }
        }

        let videoEnd = segments.map(\.end).max() ?? 0
        let totalValue = max(videoEnd, audioEnd)
        guard totalValue > 0 else { return nil }

        // Только звук (например, одни аудиоклипы) — без видеокомпозиции, превью будет чёрным.
        guard let first = segments.first else {
            return Result(playerItem: AVPlayerItem(asset: composition), asset: composition, videoComposition: nil,
                          total: Double(totalValue) / Double(timescale), aspect: 16.0 / 9.0)
        }

        // Кадр последовательности = кадр первого клипа (с учётом поворота).
        let renderSize = CGSize(width: abs(first.orientedRect.width), height: abs(first.orientedRect.height))

        // Границы интервалов: все начала и концы клипов. Почти совпадающие (до 2 тиков)
        // склеиваем, чтобы между соседними клипами не оставалось щелей.
        var bounds: [Int64] = []
        for v in Set([0, totalValue] + segments.flatMap { [$0.start, $0.end] }).sorted() {
            if let last = bounds.last, v - last <= 2 { continue }
            bounds.append(v)
        }
        if bounds.count > 1 { bounds[bounds.count - 1] = totalValue } else { bounds = [0, totalValue] }

        var instructions: [AVMutableVideoCompositionInstruction] = []
        for i in 0..<(bounds.count - 1) {
            let a = bounds[i], b = bounds[i + 1], mid = (a + b) / 2
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: CMTime(value: a, timescale: timescale),
                                                duration: CMTime(value: b - a, timescale: timescale))
            instruction.backgroundColor = CGColor(gray: 0, alpha: 1)

            // Верхний слой, покрывающий интервал; нет такого — чёрный кадр.
            let top = segments.filter { $0.start <= mid && mid < $0.end }
                .min { ($0.order, -Double($0.start)) < ($1.order, -Double($1.start)) }
            if let seg = top {
                let size = CGSize(width: abs(seg.orientedRect.width), height: abs(seg.orientedRect.height))
                let k = min(renderSize.width / max(size.width, 1), renderSize.height / max(size.height, 1))
                let t = seg.transform
                    .concatenating(CGAffineTransform(translationX: -seg.orientedRect.minX, y: -seg.orientedRect.minY))
                    .concatenating(CGAffineTransform(scaleX: k, y: k))
                    .concatenating(CGAffineTransform(translationX: (renderSize.width - size.width * k) / 2,
                                                     y: (renderSize.height - size.height * k) / 2))
                let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: seg.track)
                layer.setTransform(t, at: instruction.timeRange.start)
                instruction.layerInstructions = [layer]
            }
            instructions.append(instruction)
        }

        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = renderSize
        videoComposition.frameDuration = CMTime(seconds: 1 / fps, preferredTimescale: timescale)
        videoComposition.instructions = instructions

        let playerItem = AVPlayerItem(asset: composition)
        playerItem.videoComposition = videoComposition
        return Result(playerItem: playerItem, asset: composition, videoComposition: videoComposition, total: Double(totalValue) / Double(timescale),
                      aspect: renderSize.width / max(renderSize.height, 1))
    }
}
