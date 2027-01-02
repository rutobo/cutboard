import AppKit
import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// MARK: - Timeline Validator

/// Pure diagnostic engine that checks an assembled timeline for common editing defects
/// (pre-origin heads, sliver clips, same-layer overlaps, flash gaps, black video gaps,
/// and mid-word speech cuts).
enum TimelineValidator {
    struct ClipSnapshot {
        let id: UUID
        let name: String
        let kind: CanvasItem.Kind
        let layer: Int
        let order: CGFloat
        let timelineStart: Double
        let timelineEnd: Double
        let sourceStart: Double
        let duration: Double
        let hasAudibleAudio: Bool
        let subtitles: [TranscriptSegment]
        let audioURLPath: String?

        init(
            id: UUID,
            name: String,
            kind: CanvasItem.Kind,
            layer: Int,
            order: CGFloat,
            timelineStart: Double,
            timelineEnd: Double,
            sourceStart: Double,
            duration: Double,
            hasAudibleAudio: Bool,
            subtitles: [TranscriptSegment],
            audioURLPath: String? = nil
        ) {
            self.id = id
            self.name = name
            self.kind = kind
            self.layer = layer
            self.order = order
            self.timelineStart = timelineStart
            self.timelineEnd = timelineEnd
            self.sourceStart = sourceStart
            self.duration = duration
            self.hasAudibleAudio = hasAudibleAudio
            self.subtitles = subtitles
            self.audioURLPath = audioURLPath
        }
    }

    struct Options {
        let flashGapMaxSeconds: Double
        let minClipDurationSeconds: Double
        let midWordMarginSeconds: Double

        init(
            flashGapMaxSeconds: Double = 0.15,
            minClipDurationSeconds: Double = 0.3,
            midWordMarginSeconds: Double = 0.025
        ) {
            self.flashGapMaxSeconds = min(max(flashGapMaxSeconds, 0.01), 2.0)
            self.minClipDurationSeconds = min(max(minClipDurationSeconds, 0.01), 5.0)
            self.midWordMarginSeconds = min(max(midWordMarginSeconds, 0.005), 0.2)
        }
    }

    private struct IssueRecord {
        let timelineStart: Double
        let severity: String
        let type: String
        let payload: [String: Any]
    }

    private static func round3(_ v: Double) -> Double {
        (v * 1000).rounded() / 1000
    }

    static func validate(
        timelineID: UUID,
        timelineName: String,
        fps: Double,
        clips: [ClipSnapshot],
        options: Options = Options()
    ) -> [String: Any] {
        let eps = 0.005
        var records: [IssueRecord] = []

        // 1. Pre-origin clip check & 2. Sliver clip check.
        let twoFrameThreshold = (2.0 / max(fps, 1.0)) - 1e-4
        for clip in clips {
            if clip.timelineStart < -eps {
                let clippedHead = round3(-clip.timelineStart)
                let tlStart = round3(clip.timelineStart)
                let payload: [String: Any] = [
                    "type": "pre_origin_clip",
                    "severity": "warning",
                    "timeline_start": tlStart,
                    "timeline_end": 0.0,
                    "layer": clip.layer,
                    "clip_ids": [clip.id.uuidString],
                    "clip_name": clip.name,
                    "clipped_head_seconds": clippedHead,
                    "message": "Clip '\(clip.name)' starts \(clippedHead)s before timeline origin (0:00) and its head will be trimmed on export.",
                ]
                records.append(IssueRecord(timelineStart: tlStart, severity: "warning", type: "pre_origin_clip", payload: payload))
            }

            if clip.duration < options.minClipDurationSeconds - 1e-4 {
                let severity = clip.duration < twoFrameThreshold ? "error" : "warning"
                let tlStart = round3(clip.timelineStart)
                let tlEnd = round3(clip.timelineEnd)
                let dur = round3(clip.duration)
                let payload: [String: Any] = [
                    "type": "sliver_clip",
                    "severity": severity,
                    "timeline_start": tlStart,
                    "timeline_end": tlEnd,
                    "layer": clip.layer,
                    "clip_ids": [clip.id.uuidString],
                    "clip_name": clip.name,
                    "duration_seconds": dur,
                    "message": "Clip '\(clip.name)' is shorter than \(round3(options.minClipDurationSeconds))s (\(dur)s).",
                ]
                records.append(IssueRecord(timelineStart: tlStart, severity: severity, type: "sliver_clip", payload: payload))
            }
        }

        // 3. Per-layer overlap and flash-gap checks.
        let byLayer = Dictionary(grouping: clips, by: \.layer)
        for layer in byLayer.keys.sorted() {
            guard let layerClips = byLayer[layer], layerClips.count >= 2 else { continue }
            let sorted = layerClips.sorted {
                ($0.timelineStart, $0.timelineEnd, $0.id.uuidString)
                    < ($1.timelineStart, $1.timelineEnd, $1.id.uuidString)
            }
            var runningMaxEnd = sorted[0].timelineEnd
            var runningMaxClip = sorted[0]

            for clip in sorted.dropFirst() {
                if runningMaxEnd - clip.timelineStart > eps {
                    let overlapStart = clip.timelineStart
                    let overlapEnd = min(runningMaxEnd, clip.timelineEnd)
                    let overlapDur = max(0, overlapEnd - overlapStart)
                    let rStart = round3(overlapStart)
                    let rEnd = round3(overlapEnd)
                    let rDur = round3(overlapDur)
                    let payload: [String: Any] = [
                        "type": "same_layer_overlap",
                        "severity": "error",
                        "timeline_start": rStart,
                        "timeline_end": rEnd,
                        "layer": layer,
                        "clip_ids": [runningMaxClip.id.uuidString, clip.id.uuidString],
                        "overlap_seconds": rDur,
                        "message": "Clips '\(runningMaxClip.name)' and '\(clip.name)' overlap by \(rDur)s on layer \(layer).",
                    ]
                    records.append(IssueRecord(timelineStart: rStart, severity: "error", type: "same_layer_overlap", payload: payload))
                } else {
                    let gap = clip.timelineStart - runningMaxEnd
                    if gap > eps && gap <= options.flashGapMaxSeconds + 1e-4 {
                        let severity = layer == 0 ? "error" : "warning"
                        let rStart = round3(runningMaxEnd)
                        let rEnd = round3(clip.timelineStart)
                        let rGap = round3(gap)
                        let payload: [String: Any] = [
                            "type": "flash_gap",
                            "severity": severity,
                            "timeline_start": rStart,
                            "timeline_end": rEnd,
                            "layer": layer,
                            "clip_ids": [runningMaxClip.id.uuidString, clip.id.uuidString],
                            "gap_seconds": rGap,
                            "message": "Brief \(rGap)s flash gap between '\(runningMaxClip.name)' and '\(clip.name)' on layer \(layer).",
                        ]
                        records.append(IssueRecord(timelineStart: rStart, severity: severity, type: "flash_gap", payload: payload))
                    }
                }

                if clip.timelineEnd > runningMaxEnd {
                    runningMaxEnd = clip.timelineEnd
                    runningMaxClip = clip
                }
            }
        }

        // 4. Composed video coverage check (black_gap).
        let totalDur = max(0.0, clips.map(\.timelineEnd).max() ?? 0.0)
        let videoIntervals: [(start: Double, end: Double)] = clips
            .filter { $0.kind == .video && $0.timelineEnd > eps }
            .map { (start: max(0.0, $0.timelineStart), end: $0.timelineEnd) }
            .sorted { ($0.start, $0.end) < ($1.start, $1.end) }

        var merged: [(start: Double, end: Double)] = []
        for iv in videoIntervals {
            if let last = merged.last, iv.start <= last.end + eps {
                merged[merged.count - 1].end = max(last.end, iv.end)
            } else {
                merged.append(iv)
            }
        }

        if !merged.isEmpty {
            if merged[0].start > eps {
                let gap = merged[0].start
                let severity = gap <= options.flashGapMaxSeconds + 1e-4 ? "error" : "warning"
                let rGap = round3(gap)
                let payload: [String: Any] = [
                    "type": "black_gap",
                    "severity": severity,
                    "is_leading_gap": true,
                    "gap_seconds": rGap,
                    "timeline_start": 0.0,
                    "timeline_end": rGap,
                    "clip_ids": [String](),
                    "message": "Leading black video gap of \(rGap)s before the first video clip.",
                ]
                records.append(IssueRecord(timelineStart: 0.0, severity: severity, type: "black_gap", payload: payload))
            }

            if merged.count >= 2 {
                for i in 0..<(merged.count - 1) {
                    let gap = merged[i + 1].start - merged[i].end
                    if gap > eps {
                        let severity = gap <= options.flashGapMaxSeconds + 1e-4 ? "error" : "warning"
                        let rStart = round3(merged[i].end)
                        let rEnd = round3(merged[i + 1].start)
                        let rGap = round3(gap)
                        let payload: [String: Any] = [
                            "type": "black_gap",
                            "severity": severity,
                            "is_leading_gap": false,
                            "gap_seconds": rGap,
                            "timeline_start": rStart,
                            "timeline_end": rEnd,
                            "clip_ids": [String](),
                            "message": "Black video gap of \(rGap)s from \(rStart)s to \(rEnd)s.",
                        ]
                        records.append(IssueRecord(timelineStart: rStart, severity: severity, type: "black_gap", payload: payload))
                    }
                }
            }
        }

        let lastVideoEnd = merged.last?.end ?? 0.0
        if !clips.isEmpty && totalDur - lastVideoEnd > eps {
            let gap = totalDur - lastVideoEnd
            let severity = gap <= options.flashGapMaxSeconds + 1e-4 ? "error" : "warning"
            let rStart = round3(lastVideoEnd)
            let rEnd = round3(totalDur)
            let rGap = round3(gap)
            let payload: [String: Any] = [
                "type": "black_gap",
                "severity": severity,
                "is_leading_gap": false,
                "is_trailing_gap": true,
                "gap_seconds": rGap,
                "timeline_start": rStart,
                "timeline_end": rEnd,
                "clip_ids": [String](),
                "message": "Trailing black video gap of \(rGap)s from \(rStart)s to \(rEnd)s after the last video clip.",
            ]
            records.append(IssueRecord(timelineStart: rStart, severity: severity, type: "black_gap", payload: payload))
        }

        // 5. Mid-word speech cut check.
        let segMargin = 0.12
        let audibleByLayer = Dictionary(grouping: clips.filter(\.hasAudibleAudio), by: \.layer)
        func isContinuousThroughEdit(from clipA: ClipSnapshot, to clipB: ClipSnapshot) -> Bool {
            guard clipA.id != clipB.id,
                  let pathA = clipA.audioURLPath,
                  pathA == clipB.audioURLPath else { return false }
            let clipASourceEnd = clipA.sourceStart + clipA.duration
            return abs(clipA.timelineEnd - clipB.timelineStart) <= eps
                && abs(clipASourceEnd - clipB.sourceStart) <= eps
        }

        for clip in clips where clip.hasAudibleAudio && !clip.subtitles.isEmpty {
            let sameLayerAudible = audibleByLayer[clip.layer] ?? []
            let boundaries: [(name: String, sourceTime: Double, timelineTime: Double)] = [
                ("in", clip.sourceStart, clip.timelineStart),
                ("out", clip.sourceStart + clip.duration, clip.timelineEnd),
            ]
            for (boundaryName, bTime, tlTime) in boundaries {
                if boundaryName == "in",
                   sameLayerAudible.contains(where: { isContinuousThroughEdit(from: $0, to: clip) }) {
                    continue
                }
                if boundaryName == "out",
                   sameLayerAudible.contains(where: { isContinuousThroughEdit(from: clip, to: $0) }) {
                    continue
                }
                for seg in clip.subtitles where seg.start < bTime && bTime < seg.end {
                    if let words = seg.words, !words.isEmpty {
                        if let w = words.first(where: {
                            ($0.end - $0.start) > 2 * options.midWordMarginSeconds
                                && $0.start + options.midWordMarginSeconds < bTime
                                && bTime < $0.end - options.midWordMarginSeconds
                        }) {
                            let suggested = boundaryName == "in" ? w.start : w.end
                            let rTl = round3(tlTime)
                            let payload: [String: Any] = [
                                "type": "mid_word_cut",
                                "severity": "warning",
                                "granularity": "word",
                                "boundary": boundaryName,
                                "word": w.word,
                                "word_start": round3(w.start),
                                "word_end": round3(w.end),
                                "source_time": round3(bTime),
                                "suggested_source_time": round3(suggested),
                                "timeline_start": rTl,
                                "timeline_end": rTl,
                                "layer": clip.layer,
                                "clip_ids": [clip.id.uuidString],
                                "clip_name": clip.name,
                                "message": "Clip '\(clip.name)' \(boundaryName)-point cuts mid-word '\(w.word)' at source \(round3(bTime))s (word \(round3(w.start))s–\(round3(w.end))s).",
                            ]
                            records.append(IssueRecord(timelineStart: rTl, severity: "warning", type: "mid_word_cut", payload: payload))
                            break
                        }
                    } else if (seg.end - seg.start) > 2 * segMargin
                        && seg.start + segMargin < bTime
                        && bTime < seg.end - segMargin {
                        let suggested = boundaryName == "in" ? seg.start : seg.end
                        let rTl = round3(tlTime)
                        let payload: [String: Any] = [
                            "type": "mid_word_cut",
                            "severity": "warning",
                            "granularity": "segment",
                            "boundary": boundaryName,
                            "segment_text": seg.text,
                            "segment_start": round3(seg.start),
                            "segment_end": round3(seg.end),
                            "source_time": round3(bTime),
                            "suggested_source_time": round3(suggested),
                            "timeline_start": rTl,
                            "timeline_end": rTl,
                            "layer": clip.layer,
                            "clip_ids": [clip.id.uuidString],
                            "clip_name": clip.name,
                            "message": "Clip '\(clip.name)' \(boundaryName)-point cuts mid-segment at source \(round3(bTime))s (segment \(round3(seg.start))s–\(round3(seg.end))s).",
                        ]
                        records.append(IssueRecord(timelineStart: rTl, severity: "warning", type: "mid_word_cut", payload: payload))
                        break
                    }
                }
            }
        }

        // Sort issues by (timeline_start, severityRank, type) where "error" precedes "warning".
        records.sort { lhs, rhs in
            if lhs.timelineStart != rhs.timelineStart {
                return lhs.timelineStart < rhs.timelineStart
            }
            let lRank = lhs.severity == "error" ? 0 : 1
            let rRank = rhs.severity == "error" ? 0 : 1
            if lRank != rRank {
                return lRank < rRank
            }
            return lhs.type < rhs.type
        }

        var errorCount = 0
        var warningCount = 0
        var countsByType: [String: Int] = [:]
        for r in records {
            if r.severity == "error" {
                errorCount += 1
            } else {
                warningCount += 1
            }
            countsByType[r.type, default: 0] += 1
        }

        let videoClipCount = clips.filter { $0.kind == .video }.count
        let audioClipCount = clips.filter { $0.kind == .audio }.count
        let layersUsed = Array(Set(clips.map(\.layer))).sorted()

        return [
            "timeline_id": timelineID.uuidString,
            "timeline_name": timelineName,
            "fps": round3(fps),
            "clip_count": clips.count,
            "video_clip_count": videoClipCount,
            "audio_clip_count": audioClipCount,
            "total_duration_seconds": round3(totalDur),
            "layers_used": layersUsed,
            "ok": errorCount == 0,
            "clean": records.isEmpty,
            "error_count": errorCount,
            "warning_count": warningCount,
            "issue_count": records.count,
            "counts_by_type": countsByType,
            "issues": records.map(\.payload),
        ]
    }
}

// MARK: - Composed Timeline Sheet & Cut Inspector

/// Renders composed timeline contact sheets and side-by-side `[OUT | IN]` cut-point inspection
/// sheets directly from `SequenceBuilder`'s `AVComposition` + `AVVideoComposition`.
@MainActor
enum TimelineSheetRenderer {
    struct VideoClipMeta {
        let id: UUID
        let name: String
        let layer: Int
        let order: CGFloat
        let start: Double
        let end: Double
    }

    struct ComposedInterval {
        let start: Double
        let end: Double
        let clipID: UUID?
        let clipName: String?
        let layer: Int?
    }

    private struct CutPoint {
        let time: Double
        let outgoing: ComposedInterval
        let incoming: ComposedInterval
    }

    private static let timescale: Int64 = 60000

    private static func round3(_ v: Double) -> Double {
        (v * 1000).rounded() / 1000
    }

    /// Computes the topmost visible video clip across `[0, totalDuration]` using the exact same
    /// boundary coalescing and vertical `order` resolution as `SequenceBuilder`.
    static func buildComposedIntervals(clips: [VideoClipMeta], totalDuration: Double) -> [ComposedInterval] {
        let totalTick = CMTime(seconds: max(0, totalDuration), preferredTimescale: CMTimeScale(timescale)).value
        guard totalTick > 0 else { return [] }

        struct Segment {
            let startTick: Int64
            let endTick: Int64
            let order: CGFloat
            let meta: VideoClipMeta
        }

        var segments: [Segment] = []
        segments.reserveCapacity(clips.count)
        for clip in clips {
            guard clip.end > 1e-4 else { continue }
            let startSec = max(0.0, clip.start)
            guard clip.end - startSec > 1e-4 else { continue }
            let startTick = CMTime(seconds: startSec, preferredTimescale: CMTimeScale(timescale)).value
            let endTick = min(totalTick, CMTime(seconds: clip.end, preferredTimescale: CMTimeScale(timescale)).value)
            guard endTick > startTick else { continue }
            segments.append(Segment(startTick: startTick, endTick: endTick, order: clip.order, meta: clip))
        }

        var rawTicks: Set<Int64> = [0, totalTick]
        for seg in segments {
            rawTicks.insert(seg.startTick)
            rawTicks.insert(seg.endTick)
        }

        var bounds: [Int64] = []
        for v in rawTicks.sorted() {
            if let last = bounds.last, v - last <= 2 { continue }
            bounds.append(v)
        }
        if bounds.count > 1 {
            bounds[bounds.count - 1] = totalTick
        } else {
            bounds = [0, totalTick]
        }

        var result: [ComposedInterval] = []
        for i in 0..<(bounds.count - 1) {
            let a = bounds[i]
            let b = bounds[i + 1]
            let mid = (a + b) / 2
            let top = segments
                .filter { $0.startTick <= mid && mid < $0.endTick }
                .min { ($0.order, -Double($0.startTick)) < ($1.order, -Double($1.startTick)) }

            let startSec = Double(a) / Double(timescale)
            let endSec = Double(b) / Double(timescale)
            let iv = ComposedInterval(
                start: startSec,
                end: endSec,
                clipID: top?.meta.id,
                clipName: top?.meta.name,
                layer: top?.meta.layer
            )
            if let last = result.last, last.clipID == iv.clipID {
                result[result.count - 1] = ComposedInterval(
                    start: last.start,
                    end: iv.end,
                    clipID: last.clipID,
                    clipName: last.clipName,
                    layer: last.layer
                )
            } else {
                result.append(iv)
            }
        }
        return result
    }

    static func renderTimelineSheet(
        timelineID: UUID,
        timelineName: String,
        layers: [SequenceBuilder.Layer],
        videoMeta: [VideoClipMeta],
        fps: Double,
        start: Double? = nil,
        duration: Double? = nil,
        timestamps: [Double]? = nil,
        frameCount: Int = 12,
        tileWidth: Int = 320,
        columns: Int = 4,
        showLayerBadges: Bool = true,
        outputPath: String? = nil
    ) async throws -> [String: Any] {
        guard let built = await SequenceBuilder.build(layers, fps: fps),
              let videoComposition = built.videoComposition else {
            throw MCPError(message: "Timeline has no video clips to render.")
        }

        let intervals = buildComposedIntervals(clips: videoMeta, totalDuration: built.total)

        let sampleTimes: [Double]
        let useExactSeek: Bool
        let maxTime = max(0.0, built.total - 0.001)

        if let explicitTimestamps = timestamps, !explicitTimestamps.isEmpty {
            let clamped = explicitTimestamps
                .filter(\.isFinite)
                .prefix(24)
                .map { max(0.0, min($0, maxTime)) }
            guard !clamped.isEmpty else {
                throw MCPError(message: "No valid finite timestamps provided.")
            }
            sampleTimes = Array(clamped)
            useExactSeek = true
        } else {
            let clampedStart = max(0.0, min(start ?? 0.0, max(0.0, built.total - 0.05)))
            let span = max(0.05, min(duration ?? (built.total - clampedStart), built.total - clampedStart))
            let count = max(1, min(frameCount, 24))
            sampleTimes = (0..<count).map { i in
                clampedStart + span * (Double(i) + 0.5) / Double(count)
            }
            useExactSeek = span <= 10.0
        }

        let cols = max(1, min(columns, sampleTimes.count))
        let rows = (sampleTimes.count + cols - 1) / cols
        let tw = max(120, min(tileWidth, 640))
        let aspect = max(built.aspect, 0.25)
        let th = max(68, Int((Double(tw) / Double(aspect)).rounded()))

        let generator = AVAssetImageGenerator(asset: built.asset)
        generator.videoComposition = videoComposition
        generator.appliesPreferredTrackTransform = false
        generator.maximumSize = CGSize(width: tw * 2, height: th * 2)
        if useExactSeek {
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
        } else {
            generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 4)
            generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 4)
        }

        struct FrameEntry {
            let time: Double
            let image: CGImage?
            let interval: ComposedInterval?
        }

        var entries: [FrameEntry] = []
        entries.reserveCapacity(sampleTimes.count)
        for t in sampleTimes {
            let iv = interval(at: t, in: intervals, total: built.total)
            var cgImage: CGImage? = nil
            if iv?.clipID != nil {
                let cmTime = CMTime(seconds: t, preferredTimescale: CMTimeScale(timescale))
                if let (img, _) = try? await generator.image(at: cmTime) {
                    cgImage = img
                }
            }
            entries.append(FrameEntry(time: t, image: cgImage, interval: iv))
        }

        let sheetW = cols * tw
        let sheetH = rows * th
        let ctx = try makeGraphicsContext(width: sheetW, height: sheetH)

        ctx.setFillColor(CGColor(gray: 0.08, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: sheetW, height: sheetH))

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx

        let fontSize = max(11, CGFloat(tw) * 0.042)
        let labelAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let gapAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: max(12, CGFloat(tw) * 0.055), weight: .semibold),
            .foregroundColor: NSColor(calibratedRed: 0.85, green: 0.38, blue: 0.38, alpha: 0.9),
        ]

        for (idx, entry) in entries.enumerated() {
            let col = idx % cols
            let row = idx / cols
            let tileX = CGFloat(col * tw)
            let tileY = CGFloat((rows - 1 - row) * th)
            let tileRect = CGRect(x: tileX, y: tileY, width: CGFloat(tw), height: CGFloat(th))

            drawTileContent(image: entry.image, in: tileRect, ctx: ctx, gapAttrs: gapAttrs)

            ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.6))
            ctx.setLineWidth(1)
            ctx.stroke(tileRect.insetBy(dx: 0.5, dy: 0.5))

            let tsLabel = formatTimestamp(entry.time, precise: useExactSeek)
            drawBottomLeftBadge(tsLabel, in: tileRect, ctx: ctx, attrs: labelAttrs)

            if showLayerBadges {
                let isGap = entry.interval?.clipID == nil
                let pillText = isGap ? "GAP" : formatLayerBadge(entry.interval?.layer ?? 0)
                drawTopRightPill(pillText, isGap: isGap, in: tileRect, ctx: ctx, attrs: labelAttrs)
            }
        }

        NSGraphicsContext.restoreGraphicsState()

        let destURL = try writeJPEG(
            from: ctx,
            outputPath: outputPath,
            timelineName: timelineName,
            kindSuffix: "sheet"
        )

        let framesPayload: [[String: Any]] = entries.map { entry in
            var dict: [String: Any] = [
                "timestamp": round3(entry.time),
                "is_gap": entry.interval?.clipID == nil,
            ]
            if let cid = entry.interval?.clipID {
                dict["active_clip_id"] = cid.uuidString
            }
            if let cname = entry.interval?.clipName {
                dict["active_clip_name"] = cname
            }
            if let layer = entry.interval?.layer {
                dict["active_layer"] = layer
            }
            return dict
        }

        return [
            "output_path": destURL.path,
            "timeline_id": timelineID.uuidString,
            "timeline_name": timelineName,
            "duration_seconds": round3(built.total),
            "width": sheetW,
            "height": sheetH,
            "frame_count": entries.count,
            "timestamps": entries.map { round3($0.time) },
            "frames": framesPayload,
        ]
    }

    static func inspectCuts(
        timelineID: UUID,
        timelineName: String,
        layers: [SequenceBuilder.Layer],
        videoMeta: [VideoClipMeta],
        fps: Double,
        start: Double? = nil,
        duration: Double? = nil,
        offset: Int = 0,
        maxCuts: Int = 12,
        tileWidth: Int = 280,
        pairsPerRow: Int = 2,
        outputPath: String? = nil
    ) async throws -> [String: Any] {
        guard let built = await SequenceBuilder.build(layers, fps: fps),
              let videoComposition = built.videoComposition else {
            throw MCPError(message: "Timeline has no video clips to inspect.")
        }

        let intervals = buildComposedIntervals(clips: videoMeta, totalDuration: built.total)

        var allCuts: [CutPoint] = []
        if intervals.count >= 2 {
            for i in 0..<(intervals.count - 1) {
                let prev = intervals[i]
                let next = intervals[i + 1]
                let cutTime = prev.end
                if prev.clipID != next.clipID && cutTime > 1e-4 && cutTime < built.total - 1e-4 {
                    allCuts.append(CutPoint(time: cutTime, outgoing: prev, incoming: next))
                }
            }
        }

        let filteredCuts = allCuts.filter { cut in
            if let s = start, cut.time < s - 1e-4 { return false }
            if let d = duration, cut.time > (start ?? 0.0) + d + 1e-4 { return false }
            return true
        }

        let totalCuts = filteredCuts.count
        let safeOffset = max(0, offset)
        let limit = max(1, min(maxCuts, 24))
        let selectedCuts: [CutPoint] = safeOffset < totalCuts
            ? Array(filteredCuts[safeOffset..<min(totalCuts, safeOffset + limit)])
            : []
        let hasMore = (safeOffset + selectedCuts.count) < totalCuts

        if selectedCuts.isEmpty {
            return [
                "output_path": NSNull(),
                "timeline_id": timelineID.uuidString,
                "timeline_name": timelineName,
                "duration_seconds": round3(built.total),
                "fps": round3(fps),
                "total_cuts": totalCuts,
                "inspected_count": 0,
                "offset": safeOffset,
                "has_more": false,
                "width": 0,
                "height": 0,
                "cuts": [[String: Any]](),
            ]
        }

        let tw = max(120, min(tileWidth, 640))
        let aspect = max(built.aspect, 0.25)
        let th = max(68, Int((Double(tw) / Double(aspect)).rounded()))
        let ppr = max(1, min(pairsPerRow, min(3, selectedCuts.count)))
        let rows = (selectedCuts.count + ppr - 1) / ppr
        let dividerW = 3
        let gapX = 12
        let gapY = 12
        let pairW = tw * 2 + dividerW
        let sheetW = ppr * pairW + (ppr - 1) * gapX
        let sheetH = rows * th + (rows - 1) * gapY

        let generator = AVAssetImageGenerator(asset: built.asset)
        generator.videoComposition = videoComposition
        generator.appliesPreferredTrackTransform = false
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.maximumSize = CGSize(width: tw * 2, height: th * 2)

        struct CutEntry {
            let cut: CutPoint
            let beforeTime: Double
            let afterTime: Double
            let beforeImage: CGImage?
            let afterImage: CGImage?
        }

        let frameDur = 1.0 / max(fps, 1.0)
        var entries: [CutEntry] = []
        entries.reserveCapacity(selectedCuts.count)

        for cut in selectedCuts {
            let cutT = cut.time
            let prev = cut.outgoing
            let next = cut.incoming

            let beforeTime: Double
            if cutT - prev.start <= 2e-4 {
                beforeTime = (prev.start + cutT) / 2.0
            } else {
                beforeTime = max(prev.start + 1e-4, min(cutT - 1e-4, cutT - 0.5 * frameDur))
            }

            let afterTime: Double
            if next.end - cutT <= 2e-4 {
                afterTime = (cutT + next.end) / 2.0
            } else {
                afterTime = min(next.end - 1e-4, max(cutT + 1e-4, cutT + 0.5 * frameDur))
            }

            var beforeImage: CGImage? = nil
            if prev.clipID != nil {
                let cmTime = CMTime(seconds: beforeTime, preferredTimescale: CMTimeScale(timescale))
                if let (img, _) = try? await generator.image(at: cmTime) {
                    beforeImage = img
                }
            }

            var afterImage: CGImage? = nil
            if next.clipID != nil {
                let cmTime = CMTime(seconds: afterTime, preferredTimescale: CMTimeScale(timescale))
                if let (img, _) = try? await generator.image(at: cmTime) {
                    afterImage = img
                }
            }

            entries.append(CutEntry(
                cut: cut,
                beforeTime: beforeTime,
                afterTime: afterTime,
                beforeImage: beforeImage,
                afterImage: afterImage
            ))
        }

        let ctx = try makeGraphicsContext(width: sheetW, height: sheetH)
        ctx.setFillColor(CGColor(gray: 0.06, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: sheetW, height: sheetH))

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx

        let fontSize = max(10.5, CGFloat(tw) * 0.042)
        let labelAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let gapAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: max(12, CGFloat(tw) * 0.055), weight: .semibold),
            .foregroundColor: NSColor(calibratedRed: 0.85, green: 0.38, blue: 0.38, alpha: 0.9),
        ]

        let amberDivider = CGColor(red: 0.96, green: 0.62, blue: 0.04, alpha: 1)

        for (idx, entry) in entries.enumerated() {
            let col = idx % ppr
            let row = idx / ppr
            let pairX = CGFloat(col * (pairW + gapX))
            let pairY = CGFloat((rows - 1 - row) * (th + gapY))
            let outRect = CGRect(x: pairX, y: pairY, width: CGFloat(tw), height: CGFloat(th))
            let divRect = CGRect(x: pairX + CGFloat(tw), y: pairY, width: CGFloat(dividerW), height: CGFloat(th))
            let inRect = CGRect(x: pairX + CGFloat(tw + dividerW), y: pairY, width: CGFloat(tw), height: CGFloat(th))
            let pairRect = CGRect(x: pairX, y: pairY, width: CGFloat(pairW), height: CGFloat(th))

            drawTileContent(image: entry.beforeImage, in: outRect, ctx: ctx, gapAttrs: gapAttrs)

            ctx.setFillColor(amberDivider)
            ctx.fill(divRect)

            drawTileContent(image: entry.afterImage, in: inRect, ctx: ctx, gapAttrs: gapAttrs)

            let cutNumber = safeOffset + idx + 1
            let ts = formatTimestamp(entry.cut.time, precise: true)
            drawBottomLeftBadge("#\(cutNumber) \(ts) OUT", in: outRect, ctx: ctx, attrs: labelAttrs)
            drawBottomLeftBadge("#\(cutNumber) \(ts) IN", in: inRect, ctx: ctx, attrs: labelAttrs)

            let outIsGap = entry.cut.outgoing.clipID == nil
            let outPill = outIsGap ? "GAP" : formatLayerBadge(entry.cut.outgoing.layer ?? 0)
            drawTopRightPill(outPill, isGap: outIsGap, in: outRect, ctx: ctx, attrs: labelAttrs)

            let inIsGap = entry.cut.incoming.clipID == nil
            let inPill = inIsGap ? "GAP" : formatLayerBadge(entry.cut.incoming.layer ?? 0)
            drawTopRightPill(inPill, isGap: inIsGap, in: inRect, ctx: ctx, attrs: labelAttrs)

            ctx.setStrokeColor(CGColor(gray: 0.25, alpha: 0.8))
            ctx.setLineWidth(1)
            ctx.stroke(pairRect.insetBy(dx: 0.5, dy: 0.5))
        }

        NSGraphicsContext.restoreGraphicsState()

        let destURL = try writeJPEG(
            from: ctx,
            outputPath: outputPath,
            timelineName: timelineName,
            kindSuffix: "cuts"
        )

        let cutsPayload: [[String: Any]] = entries.enumerated().map { idx, entry in
            let outIv = entry.cut.outgoing
            let inIv = entry.cut.incoming
            var dict: [String: Any] = [
                "index": safeOffset + idx + 1,
                "time": round3(entry.cut.time),
                "before_time": round3(entry.beforeTime),
                "after_time": round3(entry.afterTime),
                "is_gap_transition": (outIv.clipID == nil || inIv.clipID == nil),
            ]
            if let id = outIv.clipID { dict["outgoing_clip_id"] = id.uuidString }
            if let name = outIv.clipName { dict["outgoing_clip_name"] = name }
            if let layer = outIv.layer { dict["outgoing_layer"] = layer }
            if let id = inIv.clipID { dict["incoming_clip_id"] = id.uuidString }
            if let name = inIv.clipName { dict["incoming_clip_name"] = name }
            if let layer = inIv.layer { dict["incoming_layer"] = layer }
            return dict
        }

        return [
            "output_path": destURL.path,
            "timeline_id": timelineID.uuidString,
            "timeline_name": timelineName,
            "duration_seconds": round3(built.total),
            "fps": round3(fps),
            "total_cuts": totalCuts,
            "inspected_count": entries.count,
            "offset": safeOffset,
            "has_more": hasMore,
            "width": sheetW,
            "height": sheetH,
            "cuts": cutsPayload,
        ]
    }

    // MARK: - Drawing & Output Helpers

    private static func interval(at t: Double, in intervals: [ComposedInterval], total: Double) -> ComposedInterval? {
        if let hit = intervals.first(where: { $0.start <= t && t < $0.end }) {
            return hit
        }
        if t >= total - 0.002 {
            return intervals.last
        }
        return nil
    }

    private static func makeGraphicsContext(width: Int, height: Int) throws -> CGContext {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw MCPError(message: "Failed to create graphics context for timeline sheet.")
        }
        return ctx
    }

    private static func drawTileContent(
        image: CGImage?,
        in tileRect: CGRect,
        ctx: CGContext,
        gapAttrs: [NSAttributedString.Key: Any]
    ) {
        if let img = image {
            let iw = CGFloat(img.width)
            let ih = CGFloat(img.height)
            let scale = min(tileRect.width / max(iw, 1), tileRect.height / max(ih, 1))
            let drawW = iw * scale
            let drawH = ih * scale
            let drawRect = CGRect(
                x: tileRect.minX + (tileRect.width - drawW) / 2,
                y: tileRect.minY + (tileRect.height - drawH) / 2,
                width: drawW,
                height: drawH
            )
            ctx.draw(img, in: drawRect)
        } else {
            ctx.setFillColor(CGColor(gray: 0.02, alpha: 1))
            ctx.fill(tileRect)
            let text = "BLACK / GAP" as NSString
            let size = text.size(withAttributes: gapAttrs)
            let origin = NSPoint(
                x: tileRect.minX + (tileRect.width - size.width) / 2,
                y: tileRect.minY + (tileRect.height - size.height) / 2
            )
            text.draw(at: origin, withAttributes: gapAttrs)
        }
    }

    private static func drawBottomLeftBadge(
        _ label: String,
        in tileRect: CGRect,
        ctx: CGContext,
        attrs: [NSAttributedString.Key: Any]
    ) {
        let textSize = (label as NSString).size(withAttributes: attrs)
        let badgeRect = CGRect(
            x: tileRect.minX + 6,
            y: tileRect.minY + 6,
            width: textSize.width + 10,
            height: textSize.height + 4
        )
        ctx.setFillColor(CGColor(gray: 0, alpha: 0.68))
        let path = CGPath(roundedRect: badgeRect, cornerWidth: 4, cornerHeight: 4, transform: nil)
        ctx.addPath(path)
        ctx.fillPath()
        (label as NSString).draw(at: NSPoint(x: badgeRect.minX + 5, y: badgeRect.minY + 2), withAttributes: attrs)
    }

    private static func drawTopRightPill(
        _ label: String,
        isGap: Bool,
        in tileRect: CGRect,
        ctx: CGContext,
        attrs: [NSAttributedString.Key: Any]
    ) {
        let textSize = (label as NSString).size(withAttributes: attrs)
        let pillW = textSize.width + 10
        let pillH = textSize.height + 4
        let pillRect = CGRect(
            x: tileRect.maxX - pillW - 6,
            y: tileRect.maxY - pillH - 6,
            width: pillW,
            height: pillH
        )
        if isGap {
            ctx.setFillColor(CGColor(red: 0.6, green: 0.14, blue: 0.14, alpha: 0.85))
        } else {
            ctx.setFillColor(CGColor(gray: 0, alpha: 0.68))
        }
        let path = CGPath(roundedRect: pillRect, cornerWidth: 4, cornerHeight: 4, transform: nil)
        ctx.addPath(path)
        ctx.fillPath()
        (label as NSString).draw(at: NSPoint(x: pillRect.minX + 5, y: pillRect.minY + 2), withAttributes: attrs)
    }

    private static func formatLayerBadge(_ layer: Int) -> String {
        if layer > 0 { return "L+\(layer)" }
        return "L\(layer)"
    }

    private static func formatTimestamp(_ seconds: Double, precise: Bool) -> String {
        let total = max(0, seconds)
        let rounded = precise ? (total * 100).rounded() / 100 : (total * 10).rounded() / 10
        let m = Int(rounded) / 60
        let s = rounded - Double(m * 60)
        return precise ? String(format: "%d:%05.2f", m, s) : String(format: "%d:%04.1f", m, s)
    }

    private static func sanitizeFilename(_ name: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = name.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let stem = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return stem.isEmpty ? "timeline" : stem
    }

    private static func writeJPEG(
        from ctx: CGContext,
        outputPath: String?,
        timelineName: String,
        kindSuffix: String
    ) throws -> URL {
        guard let sheetImage = ctx.makeImage() else {
            throw MCPError(message: "Failed to render timeline sheet image.")
        }

        let destURL: URL
        if let outputPath, !outputPath.isEmpty {
            destURL = URL(fileURLWithPath: outputPath)
            try? FileManager.default.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        } else {
            let dir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Cutboard/Previews", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let safeName = sanitizeFilename(timelineName)
            let suffix = UUID().uuidString.prefix(6)
            destURL = dir.appendingPathComponent("\(safeName)_\(kindSuffix)_\(suffix).jpg")
        }

        guard let dest = CGImageDestinationCreateWithURL(destURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw MCPError(message: "Failed to create JPEG file: \(destURL.path)")
        }
        let jpegOptions: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.78]
        CGImageDestinationAddImage(dest, sheetImage, jpegOptions as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw MCPError(message: "Failed to write JPEG file: \(destURL.path)")
        }
        return destURL
    }
}
