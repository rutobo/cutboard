import AppKit
import AVFoundation

// MARK: - Canonical TimelineLayout, Semantic Placement, Declarative Assembly & Ripple Editing

extension CanvasView {

    // MARK: - Frame Quantization & Layer Y Geometry

    func quantizeSeconds(_ sec: Double, enabled: Bool = true) -> Double {
        guard enabled else { return sec }
        let fps = ProjectSettings.shared.frameRate.fps
        return (sec * fps).rounded() / fps
    }

    func quantizeDuration(_ dur: Double, maxDuration: Double, enabled: Bool = true) -> Double {
        let fps = ProjectSettings.shared.frameRate.fps
        let minDur = 1.0 / fps
        let q = enabled ? (dur * fps).rounded() / fps : dur
        return min(max(minDur, q), max(minDur, maxDuration))
    }

    /// Checks whether an explicit `trackLayer` agrees with `frame` relative to `block.timelineBaseY`.
    func isTrackLayerConsistent(_ layer: Int, frame: CGRect, on block: CanvasItem) -> Bool {
        let baseY = block.timelineBaseY
        if layer == 0 {
            return abs(frame.minY - baseY) < 2.0
        } else if layer > 0 {
            return frame.maxY <= baseY + 2.0
        } else {
            return frame.minY >= baseY + Timeline.defaultClipHeight - 2.0
        }
    }

    /// Returns the semantic layer index of `clip` on `block` (0 = primary, +1/+2 = above, -1/-2 = below).
    func inferLayer(of clip: CanvasItem, on block: CanvasItem) -> Int {
        let baseY = block.timelineBaseY
        if let explicit = clip.trackLayer, isTrackLayerConsistent(explicit, frame: clip.frame, on: block) {
            return explicit
        }
        if abs(clip.frame.minY - baseY) < 2.0 {
            return 0
        }
        if clip.frame.maxY <= baseY + 2.0 {
            return max(1, Int(((baseY - clip.frame.maxY) / Timeline.defaultClipHeight).rounded()) + 1)
        }
        if clip.frame.minY >= baseY + Timeline.defaultClipHeight - 2.0 {
            let offsetBelow = max(0, clip.frame.minY - (baseY + Timeline.defaultClipHeight * 1.5))
            return -max(1, Int((offsetBelow / (Timeline.secondWidth * 3)).rounded()) + 1)
        }
        return 0
    }

    /// Canonical 0.0pt-flush Y origin for a clip of height `itemHeight` on `layer` of `block`.
    func laneYOrigin(
        for block: CanvasItem,
        layer: Int,
        itemHeight: CGFloat,
        among existingClips: [CanvasItem]
    ) -> CGFloat {
        let baseY = block.timelineBaseY
        let layer0Span = max(
            Timeline.defaultClipHeight * 1.5,
            existingClips.filter { inferLayer(of: $0, on: block) == 0 }.map(\.frame.height).max() ?? 0
        )
        if layer == 0 {
            return baseY
        }
        if layer > 0 {
            var bottomEdge = baseY
            if layer > 1 {
                for k in 1..<layer {
                    let span = existingClips
                        .filter { inferLayer(of: $0, on: block) == k }
                        .map(\.frame.height)
                        .max() ?? Timeline.defaultClipHeight
                    bottomEdge -= span
                }
            }
            return bottomEdge - itemHeight
        } else {
            var topEdge = baseY + layer0Span
            let absLayer = abs(layer)
            if absLayer > 1 {
                for k in 1..<absLayer {
                    let span = existingClips
                        .filter { inferLayer(of: $0, on: block) == -k }
                        .map(\.frame.height)
                        .max() ?? (Timeline.secondWidth * 3)
                    topEdge += span
                }
            }
            return topEdge
        }
    }

    // MARK: - Shared PlacementSpec & Resolution

    struct PlacementSpec {
        let timelineID: String?
        let layer: Int?
        let atSeconds: Double?
        let afterItemID: String?
        let beforeItemID: String?
        let gapSeconds: Double
        let aboveItemID: String?
        let belowItemID: String?
        let offsetSeconds: Double
        let x: Double?
        let y: Double?
        let quantizeToFrames: Bool

        var hasSemanticAnchor: Bool {
            timelineID != nil || afterItemID != nil || beforeItemID != nil
                || aboveItemID != nil || belowItemID != nil
        }

        var hasExplicitCoordinates: Bool {
            x != nil || y != nil
        }
    }

    struct ResolvedPlacement {
        let origin: CGPoint
        let ownerBlock: CanvasItem?
        let resolvedLayer: Int?
    }

    func intArg(_ args: [String: Any], _ key: String) -> Int? {
        guard let raw = args[key] else { return nil }
        if let n = raw as? NSNumber {
            guard CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
            let d = n.doubleValue
            return d.isFinite ? Int(d.rounded()) : nil
        }
        if let i = raw as? Int { return i }
        if let d = raw as? Double, d.isFinite { return Int(d.rounded()) }
        return nil
    }

    func nonEmptyStringArg(_ args: [String: Any], _ key: String) -> String? {
        guard let raw = args[key] as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func parsePlacementSpec(_ args: [String: Any]) -> Result<PlacementSpec, MCPError> {
        let timelineID = nonEmptyStringArg(args, "timeline_id")
        let afterItemID = nonEmptyStringArg(args, "after_item_id")
        let beforeItemID = nonEmptyStringArg(args, "before_item_id")
        let aboveItemID = nonEmptyStringArg(args, "above_item_id")
        let belowItemID = nonEmptyStringArg(args, "below_item_id")

        let anchorCount = [timelineID, afterItemID, beforeItemID, aboveItemID, belowItemID]
            .compactMap { $0 }.count
        guard anchorCount <= 1 else {
            return .failure(.init(
                message: "Specify at most one placement anchor among 'timeline_id', 'after_item_id', 'before_item_id', 'above_item_id', and 'below_item_id'."
            ))
        }

        let layer = intArg(args, "layer")
        let atSeconds = doubleArg(args, "at_seconds")
        if let atSeconds, !atSeconds.isFinite {
            return .failure(.init(message: "Parameter 'at_seconds' must be a finite number."))
        }
        let gapSeconds = doubleArg(args, "gap_seconds") ?? 0
        guard gapSeconds.isFinite else {
            return .failure(.init(message: "Parameter 'gap_seconds' must be a finite number."))
        }
        let offsetSeconds = doubleArg(args, "offset_seconds") ?? 0
        guard offsetSeconds.isFinite else {
            return .failure(.init(message: "Parameter 'offset_seconds' must be a finite number."))
        }
        let x = doubleArg(args, "x")
        let y = doubleArg(args, "y")
        let quantizeToFrames = args["quantize_to_frames"] as? Bool ?? true

        return .success(PlacementSpec(
            timelineID: timelineID,
            layer: layer,
            atSeconds: atSeconds,
            afterItemID: afterItemID,
            beforeItemID: beforeItemID,
            gapSeconds: gapSeconds,
            aboveItemID: aboveItemID,
            belowItemID: belowItemID,
            offsetSeconds: offsetSeconds,
            x: x,
            y: y,
            quantizeToFrames: quantizeToFrames
        ))
    }

    func resolvePlacement(
        _ spec: PlacementSpec,
        itemWidth: CGFloat,
        itemHeight: CGFloat,
        excludingIDs: Set<UUID> = [],
        fallbackOrigin: (() -> CGPoint)? = nil
    ) -> Result<ResolvedPlacement, MCPError> {
        if let tlID = spec.timelineID {
            guard let uuid = UUID(uuidString: tlID),
                  let block = item(with: uuid), block.isTimeline else {
                return .failure(.init(message: "Timeline block not found: \(tlID)"))
            }
            let layer = spec.layer ?? 0
            let existing = attachedClips(to: block).filter { !excludingIDs.contains($0.id) }
            let x: CGFloat
            if let at = spec.atSeconds {
                x = block.frame.maxX + Timeline.width(forSeconds: quantizeSeconds(max(0, at), enabled: spec.quantizeToFrames))
            } else {
                let layerEndX = existing.filter { inferLayer(of: $0, on: block) == layer }.map(\.frame.maxX).max() ?? block.frame.maxX
                let gapW = spec.gapSeconds != 0
                    ? Timeline.width(forSeconds: quantizeSeconds(spec.gapSeconds, enabled: spec.quantizeToFrames))
                    : 0
                x = layerEndX + gapW
            }
            let y = laneYOrigin(for: block, layer: layer, itemHeight: itemHeight, among: existing)
            return .success(ResolvedPlacement(origin: CGPoint(x: x, y: y), ownerBlock: block, resolvedLayer: layer))
        }

        if let afterID = spec.afterItemID {
            guard let uuid = UUID(uuidString: afterID),
                  let ref = item(with: uuid) else {
                return .failure(.init(message: "Item not found: \(afterID)"))
            }
            if ref.isTimeline {
                let layer = spec.layer ?? 0
                let existing = attachedClips(to: ref).filter { !excludingIDs.contains($0.id) }
                let x: CGFloat
                if let at = spec.atSeconds {
                    x = ref.frame.maxX + Timeline.width(forSeconds: quantizeSeconds(max(0, at), enabled: spec.quantizeToFrames))
                } else {
                    let layerEndX = existing.filter { inferLayer(of: $0, on: ref) == layer }.map(\.frame.maxX).max() ?? ref.frame.maxX
                    let gapW = Timeline.width(forSeconds: quantizeSeconds(spec.gapSeconds, enabled: spec.quantizeToFrames))
                    x = layerEndX + gapW
                }
                let y = laneYOrigin(for: ref, layer: layer, itemHeight: itemHeight, among: existing)
                return .success(ResolvedPlacement(origin: CGPoint(x: x, y: y), ownerBlock: ref, resolvedLayer: layer))
            }
            let gapW = Timeline.width(forSeconds: quantizeSeconds(spec.gapSeconds, enabled: spec.quantizeToFrames))
            let x = ref.frame.maxX + gapW
            let y = ref.frame.minY
            let owner = ownerTimeline(of: ref)
            let resolvedLayer = owner.map { inferLayer(of: ref, on: $0) }
            return .success(ResolvedPlacement(origin: CGPoint(x: x, y: y), ownerBlock: owner, resolvedLayer: resolvedLayer))
        }

        if let beforeID = spec.beforeItemID {
            guard let uuid = UUID(uuidString: beforeID),
                  let ref = item(with: uuid) else {
                return .failure(.init(message: "Item not found: \(beforeID)"))
            }
            let gapW = Timeline.width(forSeconds: quantizeSeconds(spec.gapSeconds, enabled: spec.quantizeToFrames))
            let x = ref.frame.minX - gapW - itemWidth
            let y = ref.frame.minY
            var validOwner: CanvasItem? = nil
            var resolvedLayer: Int? = nil
            if !ref.isTimeline, let owner = ownerTimeline(of: ref), x >= owner.frame.maxX - 0.5 {
                validOwner = owner
                resolvedLayer = inferLayer(of: ref, on: owner)
            }
            return .success(ResolvedPlacement(origin: CGPoint(x: x, y: y), ownerBlock: validOwner, resolvedLayer: resolvedLayer))
        }

        if let aboveID = spec.aboveItemID {
            guard let uuid = UUID(uuidString: aboveID),
                  let ref = item(with: uuid) else {
                return .failure(.init(message: "Item not found: \(aboveID)"))
            }
            let offsetW = Timeline.width(forSeconds: quantizeSeconds(spec.offsetSeconds, enabled: spec.quantizeToFrames))
            let x = ref.frame.minX + offsetW
            let y = ref.frame.minY - itemHeight
            var validOwner: CanvasItem? = nil
            var resolvedLayer: Int? = nil
            if !ref.isTimeline, let owner = ownerTimeline(of: ref), x + itemWidth > owner.frame.maxX + 0.01 {
                validOwner = owner
                let candidate = inferLayer(of: ref, on: owner) + 1
                let testFrame = CGRect(x: x, y: y, width: itemWidth, height: itemHeight)
                if isTrackLayerConsistent(candidate, frame: testFrame, on: owner) {
                    resolvedLayer = candidate
                }
            }
            return .success(ResolvedPlacement(origin: CGPoint(x: x, y: y), ownerBlock: validOwner, resolvedLayer: resolvedLayer))
        }

        if let belowID = spec.belowItemID {
            guard let uuid = UUID(uuidString: belowID),
                  let ref = item(with: uuid) else {
                return .failure(.init(message: "Item not found: \(belowID)"))
            }
            let offsetW = Timeline.width(forSeconds: quantizeSeconds(spec.offsetSeconds, enabled: spec.quantizeToFrames))
            let x = ref.frame.minX + offsetW
            let y = ref.frame.maxY
            var validOwner: CanvasItem? = nil
            var resolvedLayer: Int? = nil
            if !ref.isTimeline, let owner = ownerTimeline(of: ref), x + itemWidth > owner.frame.maxX + 0.01 {
                validOwner = owner
                let candidate = inferLayer(of: ref, on: owner) - 1
                let testFrame = CGRect(x: x, y: y, width: itemWidth, height: itemHeight)
                if isTrackLayerConsistent(candidate, frame: testFrame, on: owner) {
                    resolvedLayer = candidate
                }
            }
            return .success(ResolvedPlacement(origin: CGPoint(x: x, y: y), ownerBlock: validOwner, resolvedLayer: resolvedLayer))
        }

        if spec.hasExplicitCoordinates {
            let fallback = fallbackOrigin?() ?? toWorld(viewCenter)
            let x = spec.x.map { CGFloat($0) } ?? fallback.x
            let y = spec.y.map { CGFloat($0) } ?? fallback.y
            return .success(ResolvedPlacement(origin: CGPoint(x: x, y: y), ownerBlock: nil, resolvedLayer: nil))
        }

        if let fallbackOrigin {
            return .success(ResolvedPlacement(origin: fallbackOrigin(), ownerBlock: nil, resolvedLayer: nil))
        }

        return .failure(.init(
            message: "Specify a placement anchor ('timeline_id', 'after_item_id', 'before_item_id', 'above_item_id', 'below_item_id') or explicit 'x'/'y' coordinates."
        ))
    }

    // MARK: - MCP: place_clip

    func mcpPlaceClip(_ args: [String: Any]) -> Result<[String: Any], MCPError> {
        guard let idStr = nonEmptyStringArg(args, "id"),
              let uuid = UUID(uuidString: idStr),
              let clip = item(with: uuid),
              !clip.isTimeline,
              clip.state == .ready else {
            return .failure(.init(message: "Ready clip not found: \(args["id"] ?? "")"))
        }

        let spec: PlacementSpec
        switch parsePlacementSpec(args) {
        case .success(let parsed): spec = parsed
        case .failure(let err): return .failure(err)
        }

        let fallback: (() -> CGPoint)? = spec.hasExplicitCoordinates ? { clip.frame.origin } : nil
        let resolved: ResolvedPlacement
        switch resolvePlacement(
            spec,
            itemWidth: clip.frame.width,
            itemHeight: clip.frame.height,
            excludingIDs: [clip.id],
            fallbackOrigin: fallback
        ) {
        case .success(let r): resolved = r
        case .failure(let err): return .failure(err)
        }

        let before = snapshot()
        stopPlayback()
        clip.frame.origin = resolved.origin
        clip.trackLayer = resolved.resolvedLayer
        resolved.ownerBlock?.expandTrackEnvelope(for: clip.frame)
        recordUndo(before, name: "Place Clip")
        noAnimation { updateOverlay() }
        updateFilmstrips()
        updateHover()
        return .success(["item": mcpItem(clip)])
    }

    // MARK: - MCP: assemble_timeline

    func mcpAssembleTimeline(_ args: [String: Any]) async -> Result<[String: Any], MCPError> {
        let timelineID = nonEmptyStringArg(args, "timeline_id")
        let title = nonEmptyStringArg(args, "title")
        let rawMode = nonEmptyStringArg(args, "mode")
        let effectiveMode = rawMode ?? (timelineID == nil ? "create" : "replace")
        guard ["create", "replace", "append"].contains(effectiveMode) else {
            return .failure(.init(message: "Invalid mode '\(effectiveMode)'. Expected 'create', 'replace', or 'append'."))
        }

        var existingBlock: CanvasItem? = nil
        if effectiveMode == "replace" || effectiveMode == "append" {
            guard let tlID = timelineID,
                  let uuid = UUID(uuidString: tlID),
                  let found = item(with: uuid), found.isTimeline else {
                return .failure(.init(message: "Valid 'timeline_id' is required for mode '\(effectiveMode)'."))
            }
            existingBlock = found
        } else if timelineID != nil {
            return .failure(.init(message: "Do not specify 'timeline_id' when mode is 'create'."))
        }

        let quantizeToFrames = args["quantize_to_frames"] as? Bool ?? true
        guard let rawSegments = args["segments"] as? [[String: Any]], !rawSegments.isEmpty else {
            return .failure(.init(message: "Parameter 'segments' must be a non-empty array of segment objects."))
        }

        struct ParsedSegment {
            let index: Int
            let sourceClip: CanvasItem?
            let pathURL: URL?
            let isAudioOnlyFile: Bool
            let start: Double?
            let end: Double?
            let duration: Double?
            let layer: Int
            let atSeconds: Double?
            let gapSeconds: Double
            let audioOnly: Bool
            let muteAudio: Bool
        }

        var parsedSegments: [ParsedSegment] = []
        parsedSegments.reserveCapacity(rawSegments.count)

        // Step 1: Validate every segment specification before loading files or mutating canvas.
        for (idx, seg) in rawSegments.enumerated() {
            let sourceIDStr = nonEmptyStringArg(seg, "source_id")
            let pathStr = nonEmptyStringArg(seg, "path")
            guard sourceIDStr != nil || pathStr != nil else {
                return .failure(.init(message: "Segment \(idx) must specify either 'source_id' or 'path'."))
            }
            let audioOnly = seg["audio_only"] as? Bool ?? false
            let muteAudio = seg["mute_audio"] as? Bool ?? false
            guard !(audioOnly && muteAudio) else {
                return .failure(.init(message: "Segment \(idx): 'audio_only' and 'mute_audio' cannot both be true."))
            }

            let start = doubleArg(seg, "start")
            let end = doubleArg(seg, "end")
            let duration = doubleArg(seg, "duration")
            let atSeconds = doubleArg(seg, "at_seconds")
            let gapSeconds = doubleArg(seg, "gap_seconds") ?? 0
            let layer = intArg(seg, "layer") ?? 0

            if let s = start, !s.isFinite {
                return .failure(.init(message: "Segment \(idx): 'start' must be finite."))
            }
            if let e = end, !e.isFinite {
                return .failure(.init(message: "Segment \(idx): 'end' must be finite."))
            }
            if let d = duration, (!d.isFinite || d <= 0) {
                return .failure(.init(message: "Segment \(idx): 'duration' must be a positive finite number."))
            }
            if let at = atSeconds, (!at.isFinite || at < 0) {
                return .failure(.init(message: "Segment \(idx): 'at_seconds' must be a non-negative finite number."))
            }
            if !gapSeconds.isFinite || gapSeconds < 0 {
                return .failure(.init(message: "Segment \(idx): 'gap_seconds' must be a non-negative finite number."))
            }

            if let sourceIDStr {
                guard let uuid = UUID(uuidString: sourceIDStr),
                      let found = item(with: uuid) else {
                    return .failure(.init(message: "Segment \(idx): source clip not found: \(sourceIDStr)"))
                }
                guard !found.isTimeline else {
                    return .failure(.init(message: "Segment \(idx): cannot use a Timeline block as a source."))
                }
                guard found.state == .ready, found.fileDuration > 0 else {
                    return .failure(.init(message: "Segment \(idx): source clip is not ready."))
                }
                if muteAudio && found.kind == .audio {
                    return .failure(.init(message: "Segment \(idx): cannot mute an audio-only source."))
                }
                parsedSegments.append(ParsedSegment(
                    index: idx, sourceClip: found, pathURL: nil, isAudioOnlyFile: false,
                    start: start, end: end, duration: duration, layer: layer,
                    atSeconds: atSeconds, gapSeconds: gapSeconds, audioOnly: audioOnly, muteAudio: muteAudio
                ))
            } else {
                let path = pathStr!
                let url = URL(fileURLWithPath: path)
                guard FileManager.default.fileExists(atPath: url.path) else {
                    return .failure(.init(message: "Segment \(idx): file not found: \(path)"))
                }
                guard isVideo(url) else {
                    return .failure(.init(message: "Segment \(idx): unsupported file format: \(path)"))
                }
                let audioFile = isAudioFile(url)
                if muteAudio && audioFile {
                    return .failure(.init(message: "Segment \(idx): cannot mute an audio-only file."))
                }
                parsedSegments.append(ParsedSegment(
                    index: idx, sourceClip: nil, pathURL: url, isAudioOnlyFile: audioFile,
                    start: start, end: end, duration: duration, layer: layer,
                    atSeconds: atSeconds, gapSeconds: gapSeconds, audioOnly: audioOnly, muteAudio: muteAudio
                ))
            }
        }

        // Step 2: Pre-load unique path donors once (without touching canvas items).
        struct DonorKey: Hashable {
            let stdPath: String
            let isAudioOnlyFile: Bool
        }
        var donorByKey: [DonorKey: CanvasItem] = [:]
        for existing in registry.values where !existing.isTimeline && existing.state == .ready && existing.fileDuration > 0 {
            let key = DonorKey(stdPath: existing.url.standardizedFileURL.path, isAudioOnlyFile: existing.kind == .audio)
            if donorByKey[key] == nil {
                donorByKey[key] = existing
            }
        }

        for seg in parsedSegments where seg.sourceClip == nil {
            let url = seg.pathURL!
            let key = DonorKey(stdPath: url.standardizedFileURL.path, isAudioOnlyFile: seg.isAudioOnlyFile)
            if donorByKey[key] == nil {
                let temp = seg.isAudioOnlyFile
                    ? CanvasItem(audioFileAt: url, origin: .zero)
                    : CanvasItem(url: url, origin: .zero)
                await temp.load(skipPoster: true)
                guard temp.state == .ready, temp.fileDuration > 0 else {
                    return .failure(.init(message: "Segment \(seg.index): failed to load media file: \(url.path)"))
                }
                donorByKey[key] = temp
            }
        }

        // Step 3: Validate time ranges and audio tracks for every segment before any canvas mutation.
        struct PreparedSegment {
            let donor: CanvasItem
            let sourceFromPath: Bool
            let sourceStart: Double
            let duration: Double
            let layer: Int
            let atSeconds: Double?
            let gapSeconds: Double
            let audioMode: CanvasItem.SubclipAudioMode
        }

        let fps = ProjectSettings.shared.frameRate.fps
        let minDur = 1.0 / fps
        var prepared: [PreparedSegment] = []
        prepared.reserveCapacity(parsedSegments.count)

        for seg in parsedSegments {
            let donor: CanvasItem
            let sourceFromPath: Bool
            if let sourceClip = seg.sourceClip {
                donor = sourceClip
                sourceFromPath = false
            } else {
                let key = DonorKey(stdPath: seg.pathURL!.standardizedFileURL.path, isAudioOnlyFile: seg.isAudioOnlyFile)
                donor = donorByKey[key]!
                sourceFromPath = true
            }

            if seg.audioOnly {
                var hasAudio = (!sourceFromPath && donor.audio != nil) || donor.hasNativeAudio
                if !hasAudio {
                    let tracks = (try? await donor.asset.loadTracks(withMediaType: .audio)) ?? []
                    hasAudio = !tracks.isEmpty
                }
                guard hasAudio else {
                    return .failure(.init(message: "Segment \(seg.index): source has no audio track."))
                }
            }

            let rawStart: Double
            let rawEnd: Double
            if !sourceFromPath {
                rawStart = seg.start ?? donor.sourceStart
                if let e = seg.end {
                    rawEnd = e
                } else if let d = seg.duration {
                    rawEnd = rawStart + d
                } else if seg.start != nil {
                    rawEnd = donor.fileDuration
                } else {
                    rawEnd = donor.sourceStart + donor.duration
                }
            } else {
                rawStart = seg.start ?? 0
                if let e = seg.end {
                    rawEnd = e
                } else if let d = seg.duration {
                    rawEnd = rawStart + d
                } else {
                    rawEnd = donor.fileDuration
                }
            }

            guard rawEnd > rawStart else {
                return .failure(.init(
                    message: "Segment \(seg.index): invalid range, end (\(rawEnd)s) must be greater than start (\(rawStart)s)."
                ))
            }
            guard rawStart < donor.fileDuration else {
                return .failure(.init(
                    message: "Segment \(seg.index): start (\(rawStart)s) exceeds file duration (\(donor.fileDuration)s)."
                ))
            }

            var clampedStart = max(0, min(rawStart, max(0, donor.fileDuration - minDur)))
            let clampedEnd = max(clampedStart + minDur, min(rawEnd, donor.fileDuration))
            var dur = clampedEnd - clampedStart
            if quantizeToFrames {
                let startFrames = (clampedStart * fps).rounded()
                clampedStart = max(0, min(Double(startFrames) / fps, max(0, donor.fileDuration - minDur)))
                let segFrames = max(1, Int((dur * fps).rounded()))
                dur = min(Double(segFrames) / fps, max(minDur, donor.fileDuration - clampedStart))
            } else {
                dur = max(minDur, min(dur, max(minDur, donor.fileDuration - clampedStart)))
            }

            let audioMode: CanvasItem.SubclipAudioMode = seg.audioOnly ? .audioOnly : (seg.muteAudio ? .mute : .inherit)
            prepared.append(PreparedSegment(
                donor: donor,
                sourceFromPath: sourceFromPath,
                sourceStart: clampedStart,
                duration: dur,
                layer: seg.layer,
                atSeconds: seg.atSeconds,
                gapSeconds: seg.gapSeconds,
                audioMode: audioMode
            ))
        }

        // Step 4: Capture single undo snapshot and apply mutations atomically.
        let before = snapshot()
        stopPlayback()

        let block: CanvasItem
        switch effectiveMode {
        case "create":
            let xArg = doubleArg(args, "x")
            let yArg = doubleArg(args, "y")
            let origin: CGPoint
            if xArg != nil || yArg != nil {
                let center = toWorld(viewCenter)
                let ox = xArg.map { CGFloat($0) } ?? Timeline.snap(center.x - CanvasItem.timelineSize.width / 2)
                let oy = yArg.map { CGFloat($0) } ?? Timeline.snap(center.y - CanvasItem.timelineSize.height / 2)
                origin = CGPoint(x: ox, y: oy)
            } else if !items.isEmpty {
                let existingMaxY = items.map(\.frame.maxY).max() ?? 0
                let ox = items.first(where: \.isTimeline)?.frame.minX ?? -CanvasItem.timelineSize.width
                let oy = Timeline.snap(existingMaxY + Timeline.defaultClipHeight * 2.5)
                origin = CGPoint(x: ox, y: oy)
            } else {
                origin = CGPoint(x: -CanvasItem.timelineSize.width, y: -CanvasItem.timelineSize.height / 2)
            }
            let createdBlock = CanvasItem(timelineAt: origin)
            if let title {
                createdBlock.title = title
            } else {
                let existingCount = items.filter(\.isTimeline).count
                createdBlock.title = existingCount == 0 ? "Timeline" : "Timeline \(existingCount + 1)"
            }
            registry[createdBlock.id] = createdBlock
            items.append(createdBlock)
            noAnimation { worldLayer.addSublayer(createdBlock.layer) }
            block = createdBlock

        case "replace":
            block = existingBlock!
            if let title { block.title = title }
            let oldClips = attachedClips(to: block)
            let oldIDs = Set(oldClips.map(\.id))
            for c in oldClips {
                c.cancelFilmstrip()
                c.layer.removeFromSuperlayer()
                labels.removeValue(forKey: c.id)?.removeFromSuperlayer()
                miniPlayer.detach(itemID: c.id)
            }
            if let ph = playhead, oldIDs.contains(ph.itemID) { playhead = nil }
            for i in groups.indices { groups[i].members.subtract(oldIDs) }
            groups.removeAll { $0.members.isEmpty }
            dropStaleEditing()
            items.removeAll { oldIDs.contains($0.id) }
            selection.subtract(oldIDs)
            if let hid = hoveredID, oldIDs.contains(hid) { hoveredID = nil }
            block.applyTimelineEmpty()

        default: // "append"
            block = existingBlock!
            if let title { block.title = title }
        }

        // Pass 1: Instantiate every subclip with exact X so all clip heights across layers are known.
        let x0 = block.frame.maxX
        let existingForLayout = (effectiveMode == "append") ? attachedClips(to: block) : []
        var layerCursorX: [Int: CGFloat] = [:]
        for c in existingForLayout {
            let l = inferLayer(of: c, on: block)
            layerCursorX[l] = max(layerCursorX[l] ?? x0, c.frame.maxX)
        }

        var createdWithLayer: [(item: CanvasItem, layer: Int)] = []
        createdWithLayer.reserveCapacity(prepared.count)
        for seg in prepared {
            let segX: CGFloat
            if let at = seg.atSeconds {
                segX = x0 + Timeline.width(forSeconds: quantizeSeconds(max(0, at), enabled: quantizeToFrames))
            } else {
                let cursor = layerCursorX[seg.layer] ?? x0
                let gapW = seg.gapSeconds > 0
                    ? Timeline.width(forSeconds: quantizeSeconds(seg.gapSeconds, enabled: quantizeToFrames))
                    : 0
                segX = cursor + gapW
            }
            let subclip = CanvasItem(
                subclipOf: seg.donor,
                sourceStart: seg.sourceStart,
                duration: seg.duration,
                origin: CGPoint(x: segX, y: block.timelineBaseY),
                audioMode: seg.audioMode,
                sourceFromPath: seg.sourceFromPath
            )
            subclip.trackLayer = seg.layer
            layerCursorX[seg.layer] = max(layerCursorX[seg.layer] ?? x0, subclip.frame.maxX)
            createdWithLayer.append((subclip, seg.layer))
        }

        // Pass 2: Place layers in dependency order (0, then +1/+2/..., then -1/-2/...) so every layer is 0.0pt flush.
        var placed = existingForLayout
        let layersSet = Set(createdWithLayer.map(\.layer))
        let orderedLanes = [0].filter { layersSet.contains($0) }
            + layersSet.filter { $0 > 0 }.sorted()
            + layersSet.filter { $0 < 0 }.sorted(by: >)

        for lane in orderedLanes {
            for entry in createdWithLayer where entry.layer == lane {
                let y = laneYOrigin(for: block, layer: lane, itemHeight: entry.item.frame.height, among: placed)
                entry.item.frame.origin.y = y
                entry.item.trackLayer = lane
                block.expandTrackEnvelope(for: entry.item.frame)
                placed.append(entry.item)
            }
        }

        let created = createdWithLayer.map(\.item)
        for subclip in created {
            registry[subclip.id] = subclip
            items.append(subclip)
            noAnimation { worldLayer.addSublayer(subclip.layer) }
        }

        recordUndo(before, name: "Assemble Timeline")
        selection = Set(created.map(\.id))
        noAnimation { updateOverlay() }
        updateFilmstrips()
        updateHover()

        let attachedNow = attachedClips(to: block).filter { $0.frame.maxX > block.frame.maxX + 0.01 }
        let totalDuration = attachedNow
            .map { Double(($0.frame.maxX - block.frame.maxX) / Timeline.secondWidth) }
            .max() ?? 0

        return .success([
            "timeline": mcpItem(block),
            "mode": effectiveMode,
            "created_count": created.count,
            "layers_used": layersSet.sorted(),
            "total_duration_seconds": totalDuration,
            "items": created.map { mcpItem($0) },
        ])
    }

    // MARK: - MCP: ripple_delete

    func mcpRippleDelete(_ args: [String: Any]) -> Result<[String: Any], MCPError> {
        let rawIDs = args["ids"] as? [String]
        let startArg = doubleArg(args, "start_seconds")
        let endArg = doubleArg(args, "end_seconds")
        let isIDsMode = rawIDs != nil
        let isRangeMode = startArg != nil || endArg != nil

        guard isIDsMode != isRangeMode else {
            return .failure(.init(
                message: "Provide either 'ids' (clip mode) or both 'start_seconds' and 'end_seconds' (time-range mode), not both."
            ))
        }

        let rawScope = nonEmptyStringArg(args, "scope")
        if let rawScope, rawScope != "timeline" && rawScope != "track" {
            return .failure(.init(message: "Invalid scope '\(rawScope)'. Expected 'timeline' or 'track'."))
        }
        let quantize = args["quantize_to_frames"] as? Bool ?? true
        let oneFrame = 1.0 / ProjectSettings.shared.frameRate.fps
        let oneFrameW = Timeline.width(forSeconds: oneFrame)

        func mergeIntervals(_ raw: [(startX: CGFloat, endX: CGFloat)]) -> [(startX: CGFloat, endX: CGFloat)] {
            let sorted = raw.filter { $0.endX > $0.startX + 0.0001 }.sorted { $0.startX < $1.startX }
            var merged: [(startX: CGFloat, endX: CGFloat)] = []
            for iv in sorted {
                if let last = merged.last, iv.startX <= last.endX + 0.08 {
                    merged[merged.count - 1].endX = max(last.endX, iv.endX)
                } else {
                    merged.append(iv)
                }
            }
            return merged
        }

        func registerSplitRight(_ right: CanvasItem, after left: CanvasItem) {
            if let idx = items.firstIndex(where: { $0 === left }) {
                items.insert(right, at: idx + 1)
            } else {
                items.append(right)
            }
            registry[right.id] = right
            right.trackLayer = left.trackLayer
            for i in groups.indices where groups[i].members.contains(left.id) {
                groups[i].members.insert(right.id)
            }
            noAnimation { worldLayer.insertSublayer(right.layer, above: left.layer) }
        }

        var splitCreatedIDs: [UUID] = []
        var toDelete: [CanvasItem] = []

        func splitOrTrimForCutRange(_ clip: CanvasItem, cutStartX: CGFloat, cutEndX: CGFloat) {
            guard clip.frame.maxX > cutStartX + 0.05 && clip.frame.minX < cutEndX - 0.05 else { return }
            if clip.frame.minX >= cutStartX - 0.05 && clip.frame.maxX <= cutEndX + 0.05 {
                toDelete.append(clip)
                return
            }

            var active = clip
            // Handle left boundary (`cutStartX`)
            if active.frame.minX < cutStartX - 0.05 && active.frame.maxX > cutStartX + 0.05 {
                let leftW = cutStartX - active.frame.minX
                let rightW = active.frame.maxX - cutStartX
                if leftW >= oneFrameW - 0.01 && rightW >= oneFrameW - 0.01 {
                    let rawT = Double(leftW / Timeline.secondWidth)
                    let t = min(max(quantizeSeconds(rawT, enabled: quantize), oneFrame), active.duration - oneFrame)
                    miniPlayer.detach(itemID: active.id)
                    if let right = active.split(at: t) {
                        registerSplitRight(right, after: active)
                        splitCreatedIDs.append(right.id)
                        active = right
                    }
                } else if rightW < oneFrameW - 0.01 {
                    // Tiny tail inside cut range: trim right edge back to cutStartX.
                    let newDur = max(oneFrame, Double(leftW / Timeline.secondWidth))
                    miniPlayer.detach(itemID: active.id)
                    active.trim(sourceStart: active.sourceStart, duration: newDur, minX: active.frame.minX)
                    return
                }
                // If leftW < oneFrameW, fall through to cutEndX handling.
            }

            // Handle right boundary (`cutEndX`)
            if active.frame.maxX <= cutEndX + 0.05 {
                toDelete.append(active)
                return
            }
            if active.frame.minX < cutEndX - 0.05 && active.frame.maxX > cutEndX + 0.05 {
                let insideW = cutEndX - active.frame.minX
                let surviveW = active.frame.maxX - cutEndX
                if insideW >= oneFrameW - 0.01 && surviveW >= oneFrameW - 0.01 {
                    let rawT = Double(insideW / Timeline.secondWidth)
                    let t = min(max(quantizeSeconds(rawT, enabled: quantize), oneFrame), active.duration - oneFrame)
                    miniPlayer.detach(itemID: active.id)
                    if let right = active.split(at: t) {
                        registerSplitRight(right, after: active)
                        splitCreatedIDs.append(right.id)
                        toDelete.append(active)
                    }
                } else if surviveW < oneFrameW - 0.01 {
                    toDelete.append(active)
                } else {
                    // Tiny head inside cut range: trim left edge forward to cutEndX.
                    let delta = Double(insideW / Timeline.secondWidth)
                    let newStart = min(active.sourceStart + delta, max(0, active.fileDuration - oneFrame))
                    let newDur = max(oneFrame, active.duration - delta)
                    miniPlayer.detach(itemID: active.id)
                    active.trim(sourceStart: newStart, duration: newDur, minX: cutEndX)
                }
            }
        }

        let ownerBlock: CanvasItem?
        let effectiveScope: String
        var globalIntervals: [(startX: CGFloat, endX: CGFloat)] = []
        var rowIntervals: [(rowY: CGFloat, intervals: [(startX: CGFloat, endX: CGFloat)])] = []
        var rangeTargetLayer: Int? = nil

        let before: Snapshot

        if isRangeMode {
            guard let startSec = startArg, let endSec = endArg,
                  startSec.isFinite, endSec.isFinite, startSec >= 0, endSec > startSec else {
                return .failure(.init(message: "Parameters 'start_seconds' (>= 0) and 'end_seconds' (> start_seconds) are required."))
            }
            let block: CanvasItem?
            if let tlID = nonEmptyStringArg(args, "timeline_id") {
                guard let uuid = UUID(uuidString: tlID),
                      let found = item(with: uuid), found.isTimeline else {
                    return .failure(.init(message: "Timeline block not found: \(tlID)"))
                }
                block = found
            } else {
                block = targetBlock(nil)
            }
            guard let resolvedBlock = block else {
                return .failure(.init(message: "Timeline block not found."))
            }
            ownerBlock = resolvedBlock
            effectiveScope = rawScope ?? "timeline"
            if effectiveScope == "track" {
                guard let layer = intArg(args, "layer") else {
                    return .failure(.init(message: "Parameter 'layer' is required for time-range ripple_delete when scope is 'track'."))
                }
                rangeTargetLayer = layer
            }

            let qStart = quantizeSeconds(startSec, enabled: quantize)
            let qEnd = quantizeSeconds(endSec, enabled: quantize)
            guard qEnd > qStart else {
                return .failure(.init(message: "Quantized time range has zero duration."))
            }
            let x0 = resolvedBlock.frame.maxX
            let cutStartX = x0 + Timeline.width(forSeconds: qStart)
            let cutEndX = x0 + Timeline.width(forSeconds: qEnd)

            before = snapshot()
            stopPlayback()

            let attached = attachedClips(to: resolvedBlock)
            let candidates = (effectiveScope == "track")
                ? attached.filter { inferLayer(of: $0, on: resolvedBlock) == rangeTargetLayer! }
                : attached
            for clip in candidates {
                splitOrTrimForCutRange(clip, cutStartX: cutStartX, cutEndX: cutEndX)
            }
            globalIntervals = [(cutStartX, cutEndX)]
        } else {
            guard let rawIDs, !rawIDs.isEmpty else {
                return .failure(.init(message: "Parameter 'ids' must be a non-empty array of clip UUIDs."))
            }
            let requested = rawIDs.compactMap { UUID(uuidString: $0) }.compactMap { item(with: $0) }
            guard !requested.isEmpty else {
                return .failure(.init(message: "No clips found for the specified IDs."))
            }
            if requested.contains(where: \.isTimeline) {
                return .failure(.init(message: "Cannot ripple-delete a Timeline block; use delete_items instead."))
            }
            var seenTargets: Set<UUID> = []
            let targets = requested.filter { seenTargets.insert($0.id).inserted }
            let owners = Set(targets.compactMap { ownerTimeline(of: $0)?.id })
            if owners.count > 1 {
                return .failure(.init(message: "All clips in a single ripple_delete call must belong to the same Timeline."))
            }
            ownerBlock = owners.first.flatMap { item(with: $0) }
            effectiveScope = rawScope ?? (ownerBlock != nil ? "timeline" : "track")
            let splitOverlapping = args["split_overlapping_layers"] as? Bool ?? false

            if effectiveScope == "timeline" {
                globalIntervals = mergeIntervals(targets.map { ($0.frame.minX, $0.frame.maxX) })
            } else {
                var buckets: [(rowY: CGFloat, raw: [(CGFloat, CGFloat)])] = []
                for t in targets {
                    if let idx = buckets.firstIndex(where: { abs($0.rowY - t.frame.minY) < 0.5 }) {
                        buckets[idx].raw.append((t.frame.minX, t.frame.maxX))
                    } else {
                        buckets.append((t.frame.minY, [(t.frame.minX, t.frame.maxX)]))
                    }
                }
                rowIntervals = buckets.map { ($0.rowY, mergeIntervals($0.raw)) }
            }

            before = snapshot()
            stopPlayback()

            toDelete.append(contentsOf: targets)
            if splitOverlapping, effectiveScope == "timeline", let block = ownerBlock {
                let targetIDSet = Set(targets.map(\.id))
                for iv in globalIntervals {
                    let attachedNow = attachedClips(to: block).filter { !targetIDSet.contains($0.id) }
                    for clip in attachedNow {
                        splitOrTrimForCutRange(clip, cutStartX: iv.startX, cutEndX: iv.endX)
                    }
                }
            }
        }

        // Remove deleted clips cleanly.
        var deletedIDSet: Set<UUID> = []
        var deletedIDs: [String] = []
        for c in toDelete where deletedIDSet.insert(c.id).inserted {
            deletedIDs.append(c.id.uuidString)
            c.cancelFilmstrip()
            c.layer.removeFromSuperlayer()
            labels.removeValue(forKey: c.id)?.removeFromSuperlayer()
            miniPlayer.detach(itemID: c.id)
        }
        if let ph = playhead, deletedIDSet.contains(ph.itemID) { playhead = nil }
        for i in groups.indices { groups[i].members.subtract(deletedIDSet) }
        groups.removeAll { $0.members.isEmpty }
        dropStaleEditing()
        items.removeAll { deletedIDSet.contains($0.id) }
        selection.subtract(deletedIDSet)
        if let hid = hoveredID, deletedIDSet.contains(hid) { hoveredID = nil }

        let survivingSplitIDs = splitCreatedIDs
            .filter { !deletedIDSet.contains($0) }
            .map(\.uuidString)

        // Collect surviving clips in scope and ripple-shift them left without overlap or crossing x0.
        var surviving: [CanvasItem]
        if let block = ownerBlock {
            let attached = attachedClips(to: block)
            if effectiveScope == "timeline" {
                surviving = attached
            } else if let targetLayer = rangeTargetLayer {
                surviving = attached.filter { inferLayer(of: $0, on: block) == targetLayer }
            } else {
                surviving = attached.filter { clip in
                    rowIntervals.contains { abs(clip.frame.minY - $0.rowY) < 0.5 }
                }
            }
        } else {
            surviving = items.filter { clip in
                !clip.isTimeline && clip.state == .ready
                    && rowIntervals.contains { abs(clip.frame.minY - $0.rowY) < 0.5 }
            }
        }

        surviving.sort {
            if abs($0.frame.minX - $1.frame.minX) > 0.0001 { return $0.frame.minX < $1.frame.minX }
            return $0.frame.minY < $1.frame.minY
        }

        let minFloorX = ownerBlock?.frame.maxX ?? -.greatestFiniteMagnitude
        var processed: [CanvasItem] = []
        var shiftedCount = 0

        for clip in surviving {
            let relevant: [(startX: CGFloat, endX: CGFloat)]
            if effectiveScope == "timeline" || isRangeMode {
                relevant = globalIntervals
            } else {
                relevant = rowIntervals.first(where: { abs(clip.frame.minY - $0.rowY) < 0.5 })?.intervals ?? []
            }
            let rawShift = relevant
                .filter { $0.endX <= clip.frame.minX + 0.08 }
                .reduce(CGFloat(0)) { $0 + ($1.endX - $1.startX) }
            let prevRowMaxX = processed
                .filter { $0.frame.minY < clip.frame.maxY - 0.5 && $0.frame.maxY > clip.frame.minY + 0.5 }
                .map(\.frame.maxX)
                .max() ?? -.greatestFiniteMagnitude
            let newX = max(minFloorX, prevRowMaxX, clip.frame.minX - rawShift)
            if abs(newX - clip.frame.origin.x) > 0.0001 {
                clip.frame.origin.x = newX
                shiftedCount += 1
            }
            processed.append(clip)
        }

        if before != snapshot() {
            recordUndo(before, name: "Ripple Delete")
        }
        noAnimation { updateOverlay() }
        updateFilmstrips()
        updateHover()

        return .success([
            "deleted_ids": deletedIDs,
            "split_created_ids": survivingSplitIDs,
            "shifted_count": shiftedCount,
            "timeline": ownerBlock.map { mcpItem($0) } ?? NSNull(),
        ])
    }

    // MARK: - MCP: close_gaps

    func mcpCloseGaps(_ args: [String: Any]) -> Result<[String: Any], MCPError> {
        let block: CanvasItem?
        if let tlID = nonEmptyStringArg(args, "timeline_id") {
            guard let uuid = UUID(uuidString: tlID),
                  let found = item(with: uuid), found.isTimeline else {
                return .failure(.init(message: "Timeline block not found: \(tlID)"))
            }
            block = found
        } else {
            block = targetBlock(nil)
        }
        guard let timeline = block else {
            return .failure(.init(message: "Timeline block not found."))
        }

        let targetLayer = intArg(args, "layer")
        let minGapSeconds = max(0.0, doubleArg(args, "min_gap_seconds") ?? 0.0)
        let closeLeadingGap = args["close_leading_gap"] as? Bool ?? true
        let quantize = args["quantize_to_frames"] as? Bool ?? true
        let effectiveMinGap = quantize ? quantizeSeconds(minGapSeconds, enabled: true) : minGapSeconds
        let minGapW = max(0.001, Timeline.width(forSeconds: effectiveMinGap))
        let x0 = timeline.frame.maxX

        let before = snapshot()
        var closedGapCount = 0
        var totalRemovedWidth: CGFloat = 0
        var shiftedCount = 0

        if let targetLayer {
            // Single-layer gap closing.
            let layerClips = attachedClips(to: timeline)
                .filter { inferLayer(of: $0, on: timeline) == targetLayer }
                .sorted { $0.frame.minX < $1.frame.minX }

            var origCursorX = closeLeadingGap ? x0 : (layerClips.first?.frame.minX ?? x0)
            var newCursorX = origCursorX
            var cumulativeShift: CGFloat = 0

            for clip in layerClips {
                let origMinX = clip.frame.minX
                let origMaxX = clip.frame.maxX
                let origGap = origMinX - origCursorX
                if origGap >= minGapW {
                    closedGapCount += 1
                    totalRemovedWidth += origGap
                    cumulativeShift += origGap
                    clip.frame.origin.x = newCursorX
                    shiftedCount += 1
                } else if cumulativeShift > 0.0001 {
                    let targetX = max(x0, origMinX - cumulativeShift)
                    if abs(targetX - clip.frame.origin.x) > 0.0001 {
                        clip.frame.origin.x = targetX
                        shiftedCount += 1
                    }
                }
                origCursorX = max(origCursorX, origMaxX)
                newCursorX = max(newCursorX, clip.frame.maxX)
            }
        } else {
            // Whole-timeline sync-preserving gap closing.
            let allClips = attachedClips(to: timeline).filter { $0.frame.maxX > x0 + 0.01 }
            let rawIntervals = allClips
                .map { (start: max(x0, $0.frame.minX), end: $0.frame.maxX) }
                .sorted { $0.start < $1.start }

            var merged: [(start: CGFloat, end: CGFloat)] = []
            for iv in rawIntervals {
                if let last = merged.last, iv.start <= last.end + 0.001 {
                    merged[merged.count - 1].end = max(last.end, iv.end)
                } else {
                    merged.append(iv)
                }
            }

            var gaps: [(start: CGFloat, end: CGFloat)] = []
            if let first = merged.first {
                if closeLeadingGap, first.start - x0 >= minGapW {
                    gaps.append((x0, first.start))
                }
                if merged.count > 1 {
                    for i in 0..<(merged.count - 1) {
                        let gStart = merged[i].end
                        let gEnd = merged[i + 1].start
                        if gEnd - gStart >= minGapW {
                            gaps.append((gStart, gEnd))
                        }
                    }
                }
            }

            closedGapCount = gaps.count
            totalRemovedWidth = gaps.reduce(CGFloat(0)) { $0 + ($1.end - $1.start) }

            for clip in allClips {
                let shift = gaps
                    .filter { $0.end <= clip.frame.minX + 0.08 }
                    .reduce(CGFloat(0)) { $0 + ($1.end - $1.start) }
                if shift > 0.0001 {
                    let targetX = max(x0, clip.frame.minX - shift)
                    if abs(targetX - clip.frame.origin.x) > 0.0001 {
                        clip.frame.origin.x = targetX
                        shiftedCount += 1
                    }
                }
            }
        }

        if shiftedCount > 0 {
            stopPlayback()
            recordUndo(before, name: "Close Gaps")
            noAnimation { updateOverlay() }
            updateFilmstrips()
            updateHover()
        }

        return .success([
            "closed_gap_count": closedGapCount,
            "removed_seconds": Double(totalRemovedWidth / Timeline.secondWidth),
            "shifted_count": shiftedCount,
            "timeline": mcpItem(timeline),
        ])
    }
}
