import AVFoundation

/// Assembles canvas clips into a single `AVComposition` for seamless playback.
/// Media files are never copied — the composition only references time ranges.
///
/// Each clip is placed at its `start` offset. When clips overlap in time
/// (stacked vertically on the canvas), the **topmost** clip (smallest `order`) is visible,
/// matching upper tracks in traditional NLEs. Audio from all clips is mixed together.
///
/// Clips with different resolutions or orientations are letterboxed into the first clip's frame.
@MainActor
enum SequenceBuilder {
    struct Layer {
        let item: CanvasItem
        /// Clip start offset from the beginning of the composition, in seconds.
        let start: Double
        /// Vertical position on the canvas: smaller = higher = overrides clips below.
        let order: CGFloat
    }

    struct Result {
        let playerItem: AVPlayerItem
        /// For export.
        let asset: AVAsset
        let videoComposition: AVVideoComposition?
        let audioMix: AVAudioMix?
        let total: Double
        let aspect: CGFloat
    }

    private struct Segment {
        let track: AVMutableCompositionTrack
        let transform: CGAffineTransform
        let orientedRect: CGRect
        let start: Int64   // in `timescale` ticks
        let end: Int64
        let order: CGFloat
    }

    private struct AudioSegment {
        let track: AVMutableCompositionTrack
        let start: Int64
        let end: Int64
        let gainDB: Double
        let fadeIn: Double?
        let fadeOut: Double?
    }

    private struct LayerSpec: @unchecked Sendable {
        let kind: CanvasItem.Kind
        let asset: AVURLAsset
        let audio: LinkedAudio?
        let audibleRange: ClosedRange<Double>?
        let sourceStart: Double
        let duration: Double
        let start: Double
        let order: CGFloat
        let audioGainDB: Double
        let audioFadeInSeconds: Double?
        let audioFadeOutSeconds: Double?
    }

    private struct BuiltComposition: @unchecked Sendable {
        let asset: AVMutableComposition
        let videoComposition: AVVideoComposition?
        let audioMix: AVAudioMix?
        let total: Double
        let aspect: CGFloat
    }

    nonisolated static func linearGain(fromDB db: Double) -> Float {
        if db <= -60.0 { return 0.0 }
        let clamped = min(max(db, -60.0), 24.0)
        return Float(pow(10.0, clamped / 20.0))
    }

    private nonisolated static let timescale: CMTimeScale = 60000

    static func build(_ layers: [Layer], fps: Double) async -> Result? {
        guard !Task.isCancelled else { return nil }
        let defaultCrossfadeFrames = ProjectSettings.shared.audioCrossfadeFrames
        let specs: [LayerSpec] = layers
            .sorted(by: { ($0.start, $0.order) < ($1.start, $1.order) })
            .map { layer in
                let item = layer.item
                return LayerSpec(
                    kind: item.kind,
                    asset: item.asset,
                    audio: item.audio,
                    audibleRange: item.audibleRange,
                    sourceStart: item.sourceStart,
                    duration: item.duration,
                    start: layer.start,
                    order: layer.order,
                    audioGainDB: item.audioGainDB,
                    audioFadeInSeconds: item.audioFadeInSeconds,
                    audioFadeOutSeconds: item.audioFadeOutSeconds
                )
            }

        let buildTask = Task.detached(priority: .userInitiated) { () -> BuiltComposition? in
            let composition = AVMutableComposition()
            var segments: [Segment] = []
            var audioSegments: [AudioSegment] = []

            // Pack non-overlapping clips into the minimum number of tracks (interval packing):
            // a sequential timeline of 36–75 clips uses 1 video + 1 audio track instead of 72–150,
            // speeding up AVPlayer seek and playback startup from ~1.5–2.5 s to ~35–150 ms.
            var videoTracks: [(track: AVMutableCompositionTrack, end: Int64)] = []
            var audioTracks: [(track: AVMutableCompositionTrack, end: Int64)] = []

            func pickTrack(_ pool: inout [(track: AVMutableCompositionTrack, end: Int64)],
                           mediaType: AVMediaType, start: Int64) -> (index: Int, start: Int64)? {
                if let idx = pool.firstIndex(where: { $0.end <= start }) {
                    return (idx, start)
                }
                // Rounding jitter on abutting clips (1–2 ticks = <=0.03 ms) should not allocate extra tracks.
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

            func loadVideoTrack(for asset: AVURLAsset) async -> (AVAssetTrack, CGSize, CGAffineTransform)? {
                if Task.isCancelled { return nil }
                if let track = try? await asset.loadTracks(withMediaType: .video).first,
                   let (natural, transform) = try? await track.load(.naturalSize, .preferredTransform) {
                    return (track, natural, transform)
                }
                if Task.isCancelled { return nil }
                let fallback = AVURLAsset(url: asset.url)
                if let track = try? await fallback.loadTracks(withMediaType: .video).first,
                   let (natural, transform) = try? await track.load(.naturalSize, .preferredTransform) {
                    return (track, natural, transform)
                }
                return nil
            }

            func loadAudioTrack(for asset: AVURLAsset, url: URL) async -> AVAssetTrack? {
                if Task.isCancelled { return nil }
                if let track = try? await asset.loadTracks(withMediaType: .audio).first {
                    return track
                }
                if Task.isCancelled { return nil }
                let fallback = AVURLAsset(url: url)
                if let track = try? await fallback.loadTracks(withMediaType: .audio).first {
                    return track
                }
                return nil
            }

            for spec in specs {
                if Task.isCancelled { return nil }

                // Video track — video clips only.
                if spec.kind == .video,
                   let (source, natural, transform) = await loadVideoTrack(for: spec.asset) {
                    if Task.isCancelled { return nil }
                    // Trim clips starting before composition time 0 (or left of the Timeline block on export).
                    var startSec = spec.start, head = 0.0, length = spec.duration
                    if startSec < 0 { head = -startSec; length -= head; startSec = 0 }
                    let rawStart = CMTime(seconds: startSec, preferredTimescale: timescale).value
                    if length > 1e-4, let picked = pickTrack(&videoTracks, mediaType: .video, start: rawStart) {
                        let at = CMTime(value: picked.start, timescale: timescale)
                        let range = CMTimeRange(start: CMTime(seconds: spec.sourceStart + head, preferredTimescale: timescale),
                                                duration: CMTime(seconds: length, preferredTimescale: timescale))
                        let videoTrack = videoTracks[picked.index].track
                        if (try? videoTrack.insertTimeRange(range, of: source, at: at)) != nil {
                            let end = at.value + range.duration.value
                            videoTracks[picked.index].end = end
                            segments.append(Segment(track: videoTrack, transform: transform,
                                                    orientedRect: CGRect(origin: .zero, size: natural).applying(transform),
                                                    start: at.value, end: end, order: spec.order))
                        }
                    }
                }

                if Task.isCancelled { return nil }

                // Audio linked to the clip (its own track, merged audio, or an audio clip).
                // Overlapping clips go onto separate audio tracks and mix together;
                // sequential clips reuse a single track.
                if let link = spec.audio, let audible = spec.audibleRange,
                   let source = await loadAudioTrack(for: link.asset, url: link.url) {
                    if Task.isCancelled { return nil }
                    var startSec = spec.start + audible.lowerBound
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
                            audioSegments.append(AudioSegment(
                                track: audioTrack,
                                start: at.value,
                                end: end,
                                gainDB: spec.audioGainDB,
                                fadeIn: spec.audioFadeInSeconds,
                                fadeOut: spec.audioFadeOutSeconds
                            ))
                        }
                    }
                }
            }

            if Task.isCancelled { return nil }

            let videoEnd = segments.map(\.end).max() ?? 0
            let totalValue = max(videoEnd, audioEnd)
            guard totalValue > 0 else { return nil }

            // Build per-clip audio gain and cut-hygiene micro-fade mix.
            let autoFadeSec = defaultCrossfadeFrames > 0 ? (Double(defaultCrossfadeFrames) * 0.5 / max(fps, 1.0)) : 0.0
            let needsAudioMix = audioSegments.contains { seg in
                abs(seg.gainDB) > 1e-4 || seg.fadeIn != nil || seg.fadeOut != nil || autoFadeSec > 0
            }

            var audioMix: AVAudioMix? = nil
            if needsAudioMix {
                var byTrack: [CMPersistentTrackID: (track: AVMutableCompositionTrack, segs: [AudioSegment])] = [:]
                for seg in audioSegments {
                    if var entry = byTrack[seg.track.trackID] {
                        entry.segs.append(seg)
                        byTrack[seg.track.trackID] = entry
                    } else {
                        byTrack[seg.track.trackID] = (seg.track, [seg])
                    }
                }

                var allParams: [AVMutableAudioMixInputParameters] = []
                for (_, entry) in byTrack.sorted(by: { $0.key < $1.key }) {
                    let params = AVMutableAudioMixInputParameters(track: entry.track)
                    let sortedSegs = entry.segs.sorted { $0.start < $1.start }
                    for seg in sortedSegs {
                        let segDur = Double(seg.end - seg.start) / Double(timescale)
                        guard segDur > 1e-5 else { continue }
                        let g = linearGain(fromDB: seg.gainDB)
                        let reqIn = max(0, seg.fadeIn ?? autoFadeSec)
                        let reqOut = max(0, seg.fadeOut ?? autoFadeSec)
                        let maxHalf = segDur * 0.45
                        let fadeIn = min(reqIn, maxHalf)
                        let fadeOut = min(reqOut, maxHalf)
                        let startCM = CMTime(value: seg.start, timescale: timescale)

                        if g <= 1e-5 {
                            params.setVolume(0.0, at: startCM)
                        } else {
                            var inEndVal = seg.start
                            if fadeIn > 1e-4 {
                                let inDur = CMTime(seconds: fadeIn, preferredTimescale: timescale)
                                if inDur.value >= 1 {
                                    params.setVolumeRamp(
                                        fromStartVolume: 0.0,
                                        toEndVolume: g,
                                        timeRange: CMTimeRange(start: startCM, duration: inDur)
                                    )
                                    inEndVal = seg.start + inDur.value
                                } else {
                                    params.setVolume(g, at: startCM)
                                }
                            } else {
                                params.setVolume(g, at: startCM)
                            }
                            if fadeOut > 1e-4 {
                                let outDur = CMTime(seconds: fadeOut, preferredTimescale: timescale)
                                let outStartVal = max(inEndVal, seg.end - outDur.value)
                                if seg.end > outStartVal {
                                    let outStart = CMTime(value: outStartVal, timescale: timescale)
                                    let actualOutDur = CMTime(value: seg.end - outStartVal, timescale: timescale)
                                    params.setVolumeRamp(
                                        fromStartVolume: g,
                                        toEndVolume: 0.0,
                                        timeRange: CMTimeRange(start: outStart, duration: actualOutDur)
                                    )
                                }
                            }
                        }
                    }
                    allParams.append(params)
                }

                if !allParams.isEmpty {
                    let mix = AVMutableAudioMix()
                    mix.inputParameters = allParams
                    audioMix = mix
                }
            }

            if Task.isCancelled { return nil }

            // Audio-only sequence (e.g. only audio clips) — no video composition, preview stays black.
            guard let first = segments.first else {
                return BuiltComposition(
                    asset: composition,
                    videoComposition: nil,
                    audioMix: audioMix,
                    total: Double(totalValue) / Double(timescale),
                    aspect: 16.0 / 9.0
                )
            }

            // Sequence frame size = first clip's oriented frame size, rounded to even pixels >= 2 for H.264 export.
            let renderSize = CGSize(
                width: CGFloat(max(2, Int(abs(first.orientedRect.width).rounded()) & ~1)),
                height: CGFloat(max(2, Int(abs(first.orientedRect.height).rounded()) & ~1))
            )

            // Interval boundaries: all clip starts and ends. Coalesce near-identical edges (<=2 ticks)
            // so no black gaps appear between abutting clips.
            var bounds: [Int64] = []
            for v in Set([0, totalValue] + segments.flatMap { [$0.start, $0.end] }).sorted() {
                if let last = bounds.last, v - last <= 2 { continue }
                bounds.append(v)
            }
            if bounds.count > 1 { bounds[bounds.count - 1] = totalValue } else { bounds = [0, totalValue] }

            var instructions: [AVMutableVideoCompositionInstruction] = []
            for i in 0..<(bounds.count - 1) {
                if Task.isCancelled { return nil }
                let a = bounds[i], b = bounds[i + 1], mid = (a + b) / 2
                let instruction = AVMutableVideoCompositionInstruction()
                instruction.timeRange = CMTimeRange(start: CMTime(value: a, timescale: timescale),
                                                    duration: CMTime(value: b - a, timescale: timescale))
                instruction.backgroundColor = CGColor(gray: 0, alpha: 1)

                // Topmost layer covering this interval; black frame if none.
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

            if Task.isCancelled { return nil }

            let videoComposition = AVMutableVideoComposition()
            videoComposition.renderSize = renderSize
            videoComposition.frameDuration = CMTime(seconds: 1 / fps, preferredTimescale: timescale)
            videoComposition.instructions = instructions

            return BuiltComposition(
                asset: composition,
                videoComposition: videoComposition,
                audioMix: audioMix,
                total: Double(totalValue) / Double(timescale),
                aspect: renderSize.width / max(renderSize.height, 1)
            )
        }

        let built = await withTaskCancellationHandler {
            await buildTask.value
        } onCancel: {
            buildTask.cancel()
        }
        guard !Task.isCancelled, let built else { return nil }
        let playerItem = AVPlayerItem(asset: built.asset)
        playerItem.videoComposition = built.videoComposition
        playerItem.audioMix = built.audioMix
        return Result(
            playerItem: playerItem,
            asset: built.asset,
            videoComposition: built.videoComposition,
            audioMix: built.audioMix,
            total: built.total,
            aspect: built.aspect
        )
    }
}
