import AppKit
import AVFoundation

/// Video object on the canvas. Stores only metadata and thumbnails —
/// the media file stays on disk and is decoded on demand (by the mini player).
///
/// A filmstrip runs along the clip: tiles match the clip height and video aspect ratio,
/// each showing the frame at its left edge. Shorter clips fit more tiles,
/// so clip height controls filmstrip density.
@MainActor
final class CanvasItem {
    /// `block` is not a video, but a "Timeline" marker block (tracks attach to its right for export).
    /// All clip operations require `.ready`, so they skip timeline blocks.
    enum State { case loading, ready, failed, block }

    let id: UUID
    let url: URL
    let asset: AVURLAsset
    let layer = CALayer()

    /// Position and size in canvas world coordinates.
    var frame: CGRect {
        didSet {
            syncLayer()
            if frame.size != oldValue.size { relayout() }
        }
    }
    private(set) var state: State = .loading
    /// Clip duration on the canvas (after a razor cut, the length of the piece).
    private(set) var duration: Double = 0
    /// Start offset within the source file, in seconds.
    private(set) var sourceStart: Double = 0
    /// Full source file duration — the maximum length the clip can be extended to.
    private(set) var fileDuration: Double = 0
    private(set) var aspect: CGFloat = 16.0 / 9.0

    /// Video or detached audio.
    enum Kind { case video, audio }
    enum SubclipAudioMode { case inherit, mute, audioOnly }
    private(set) var kind: Kind = .video
    var isAudio: Bool { kind == .audio }
    private(set) var hasNativeAudio: Bool = false

    /// Clip audio. Video clips default to their own track (nil if silent
    /// or detached). Audio clips always have one.
    var audio: LinkedAudio?

    /// Subtitles (timecodes in source-file seconds — stay in sync across splits and trims).
    var subtitles: [TranscriptSegment] = []

    /// Named markers anchored in source-file seconds (stay in sync across splits and trims).
    var markers: [ClipMarker] = []

    /// Optional free-form note attached to the clip.
    var note: String? = nil

    /// Per-clip audio gain in decibels (`0.0` = unity, range `-60.0...24.0`).
    var audioGainDB: Double = 0.0
    /// Explicit audio fade-in duration in seconds (`nil` = automatic cut-hygiene micro-fade).
    var audioFadeInSeconds: Double? = nil
    /// Explicit audio fade-out duration in seconds (`nil` = automatic cut-hygiene micro-fade).
    var audioFadeOutSeconds: Double? = nil

    /// Live transcription progress (`0.0...1.0`) shown as a left-to-right sweep overlay on the clip or timeline block; `nil` when idle.
    var transcriptionProgress: Double? = nil {
        didSet { updateTranscriptionOverlay() }
    }

    /// Subtitle text at `localTime` (seconds from the start of the clip).
    func subtitleText(atClipTime localTime: Double) -> String? {
        guard !subtitles.isEmpty else { return nil }
        let t = sourceStart + localTime
        return subtitles.first(where: { t >= $0.start - 0.05 && t <= $0.end + 0.05 })?.text
    }

    /// Clip range (in clip seconds) where audio is actually present.
    var audibleRange: ClosedRange<Double>? {
        guard let a = audio else { return nil }
        let a0 = max(0, a.rangeStart - a.zero), a1 = min(duration, a.rangeEnd - a.zero)
        return a1 > a0 + 1e-4 ? a0...a1 : nil
    }

    // Audio strip layers: background and waveform.
    private let audioBackground = CALayer()
    private let waveLayer = CAShapeLayer()
    private let videoBackground = CALayer()

    // Live transcription sweep overlay layers (lazily attached).
    private var transcriptionFillLayer: CAGradientLayer?
    private var transcriptionEdgeLayer: CALayer?
    private var transcriptionBarLayer: CALayer?

    var name: String {
        if isTimeline { return title }
        return isAudio ? "♪ " + url.lastPathComponent : url.lastPathComponent
    }
    /// Title of the Timeline block (renamed via double-click).
    var title = "Timeline"
    /// Base Y coordinate of the Timeline block (for primary track placement).
    var timelineBaseY: CGFloat = 0
    /// Vertical corridor bounds (world Y) remembered for a Timeline block's attached tracks.
    var trackEnvelopeTop: CGFloat = 0
    var trackEnvelopeBottom: CGFloat = 0
    /// Explicit semantic track layer for clips attached to a timeline (0 = primary, +1/+2 = above, -1/-2 = below).
    var trackLayer: Int? = nil
    /// Whether the Timeline block height has been auto-fitted to its attached track.
    var timelineAutoSized = false
    /// How far the block visually extends above its frame (world units): set by the canvas
    /// so the block top aligns with the track ruler top at any zoom level.
    var visualTopExtension: CGFloat = 0 {
        didSet { if abs(visualTopExtension - oldValue) > 0.0001 { syncLayer() } }
    }
    /// Frame including the upward visual extension (for drawing, selection, and hit testing).
    var visualFrame: CGRect {
        CGRect(x: frame.minX, y: frame.minY - visualTopExtension,
               width: frame.width, height: frame.height + visualTopExtension)
    }
    var isTimeline: Bool { state == .block }

    /// Size of a Timeline block: height of a standard clip (16:9 frame), width of 11 grid dots.
    static let timelineSize = CGSize(width: Timeline.width(forSeconds: 11), height: Timeline.defaultClipHeight)

    /// Black "Timeline" block. The label is drawn by the canvas.
    init(id: UUID = UUID(), timelineAt origin: CGPoint) {
        self.id = id
        url = URL(string: "timeline://block")!
        asset = AVURLAsset(url: url) // never loaded — placeholder only
        frame = CGRect(origin: origin, size: Self.timelineSize)
        timelineBaseY = origin.y
        trackEnvelopeTop = origin.y
        trackEnvelopeBottom = origin.y + Timeline.defaultClipHeight * 1.5
        state = .block
        setupLayer()
        layer.backgroundColor = NSColor.black.cgColor
        syncLayer()
    }

    /// Auto-fit a Timeline block to its attached clips without ever mutating `timelineBaseY`.
    func applyTimelineAutoFit(top: CGFloat, bottom: CGFloat) {
        let target = CGRect(
            x: frame.minX,
            y: top,
            width: frame.width,
            height: max(Self.timelineSize.height, bottom - top)
        )
        if frame != target { frame = target }
        timelineAutoSized = true
        trackEnvelopeTop = min(timelineBaseY, top)
        trackEnvelopeBottom = max(timelineBaseY + Timeline.defaultClipHeight * 1.5, bottom)
    }

    /// Reset an empty Timeline block back to its default size at `timelineBaseY`.
    func applyTimelineEmpty() {
        let target = CGRect(
            x: frame.minX,
            y: timelineBaseY,
            width: Self.timelineSize.width,
            height: Self.timelineSize.height
        )
        if frame != target { frame = target }
        timelineAutoSized = false
        visualTopExtension = 0
        trackEnvelopeTop = timelineBaseY
        trackEnvelopeBottom = timelineBaseY + Timeline.defaultClipHeight * 1.5
    }

    /// Expand a Timeline block's vertical corridor to cover a newly placed clip.
    func expandTrackEnvelope(for clipFrame: CGRect) {
        trackEnvelopeTop = min(trackEnvelopeTop, clipFrame.minY)
        trackEnvelopeBottom = max(trackEnvelopeBottom, clipFrame.maxY)
    }

    // MARK: Filmstrip state

    private var poster: CGImage?
    private var tiles: [CALayer] = []
    private var tileKeys: [Int64] = []          // tile frame timestamp in file, ms
    private var thumbs: [Int64: CGImage] = [:]
    private var thumbOrder: [Int64] = []        // load order for cache eviction
    private var pending: [Int64] = []
    private var worker: Task<Void, Never>?
    private var visibleKeys: Set<Int64> = []

    /// Maximum thumbnails kept in memory per clip.
    private static let thumbBudget = 100
    /// Cap on tiles per clip — beyond this, tiles widen and frames crop.
    private static let maxTiles = 400

    private var _stripGenerator: AVAssetImageGenerator?

    private func ensureStripGenerator() -> AVAssetImageGenerator {
        if let g = _stripGenerator { return g }
        let g = AVAssetImageGenerator(asset: asset)
        g.appliesPreferredTrackTransform = true
        g.maximumSize = CGSize(width: 480, height: 200)
        // Small tolerance lets the decoder pick the nearest keyframe, which is much faster.
        g.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 10)
        g.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 10)
        _stripGenerator = g
        return g
    }

    /// - Parameter origin: top-left corner; left edge is the clip start on the time axis.
    init(id: UUID = UUID(), url: URL, origin: CGPoint) {
        self.id = id
        self.url = url
        self.asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        // Placeholder 10-second width until duration is loaded.
        self.frame = CGRect(origin: origin,
                            size: CGSize(width: Timeline.width(forSeconds: 10), height: Timeline.defaultClipHeight))
        setupLayer()
        syncLayer()
    }

    /// Audio file (mp3, wav, m4a…) — starts as an audio clip. Duration is loaded in `load()`.
    init(id: UUID = UUID(), audioFileAt url: URL, origin: CGPoint) {
        self.id = id
        self.url = url
        self.asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        self.frame = CGRect(origin: origin,
                            size: CGSize(width: Timeline.width(forSeconds: 10), height: Timeline.secondWidth * 3))
        kind = .audio
        setupLayer()
        styleAsAudio()
        syncLayer()
    }

    /// Slice of an already-loaded clip (for razor cut): same file and asset, different range.
    private init(id: UUID = UUID(), pieceOf parent: CanvasItem, sourceStart: Double, duration: Double, frame: CGRect) {
        self.id = id
        url = parent.url
        asset = parent.asset
        self.frame = frame
        self.sourceStart = sourceStart
        self.duration = duration
        fileDuration = parent.fileDuration
        aspect = parent.aspect
        state = parent.state
        hasNativeAudio = parent.hasNativeAudio
        poster = parent.poster
        // Thumbnails are keyed by file timestamp — shared across pieces of the same file.
        thumbs = parent.thumbs
        thumbOrder = parent.thumbOrder
        kind = parent.kind
        // Right piece keeps the same audio, shifted so time 0 aligns with the cut point.
        audio = parent.audio?.shifted(by: sourceStart - parent.sourceStart)
        subtitles = parent.subtitles
        markers = parent.markers
        note = parent.note
        audioGainDB = parent.audioGainDB
        audioFadeInSeconds = nil
        audioFadeOutSeconds = parent.audioFadeOutSeconds
        trackLayer = parent.trackLayer
        setupLayer()
        if kind == .audio { styleAsAudio() }
        syncLayer()
        relayout()
    }

    /// Non-destructive subclip derived from a loaded donor clip (or source file).
    init(
        id: UUID = UUID(),
        subclipOf donor: CanvasItem,
        sourceStart: Double,
        duration: Double,
        origin: CGPoint,
        audioMode: SubclipAudioMode,
        sourceFromPath: Bool = false
    ) {
        self.id = id
        url = donor.url
        asset = donor.asset
        fileDuration = donor.fileDuration
        aspect = donor.aspect
        state = .ready
        hasNativeAudio = donor.hasNativeAudio
        self.sourceStart = sourceStart
        self.duration = duration

        let resolvedKind: Kind
        let resolvedAudio: LinkedAudio?
        switch audioMode {
        case .audioOnly:
            resolvedKind = .audio
            if !sourceFromPath, let donorAudio = donor.audio {
                resolvedAudio = donorAudio.shifted(by: sourceStart - donor.sourceStart)
            } else {
                resolvedAudio = LinkedAudio(
                    asset: donor.asset,
                    url: donor.url,
                    zero: sourceStart,
                    rangeStart: 0,
                    rangeEnd: donor.fileDuration
                )
            }
        case .mute:
            resolvedKind = .video
            resolvedAudio = nil
        case .inherit:
            resolvedKind = donor.kind
            if sourceFromPath {
                if donor.hasNativeAudio {
                    resolvedAudio = LinkedAudio(
                        asset: donor.asset,
                        url: donor.url,
                        zero: sourceStart,
                        rangeStart: 0,
                        rangeEnd: donor.fileDuration
                    )
                } else {
                    resolvedAudio = nil
                }
            } else {
                resolvedAudio = donor.audio?.shifted(by: sourceStart - donor.sourceStart)
            }
        }

        let hasAudible: Bool
        if let a = resolvedAudio {
            let a0 = max(0, a.rangeStart - a.zero)
            let a1 = min(duration, a.rangeEnd - a.zero)
            hasAudible = a1 > a0 + 1e-4
        } else {
            hasAudible = false
        }

        let width = Timeline.width(forSeconds: duration)
        let height: CGFloat
        if resolvedKind == .audio {
            height = Timeline.secondWidth * 3
        } else if !hasAudible {
            height = Timeline.defaultClipHeight
        } else if !sourceFromPath, donor.audibleRange != nil {
            height = donor.frame.height
        } else {
            height = Timeline.defaultClipHeight * 1.5
        }

        self.kind = resolvedKind
        self.audio = resolvedAudio
        self.frame = CGRect(origin: origin, size: CGSize(width: width, height: height))
        if resolvedKind == .video {
            poster = donor.poster
            thumbs = donor.thumbs
            thumbOrder = donor.thumbOrder
        }
        subtitles = donor.subtitles
        markers = sourceFromPath ? [] : donor.markers
        note = sourceFromPath ? nil : donor.note
        audioGainDB = sourceFromPath ? 0.0 : donor.audioGainDB
        setupLayer()
        if resolvedKind == .audio {
            styleAsAudio()
        } else if let poster {
            layer.contents = poster
        }
        syncLayer()
        relayout()
    }

    /// Audio clip detached from a video: same file, audio only.
    init(id: UUID = UUID(), audioFrom link: LinkedAudio, sourceStart: Double, duration: Double, frame: CGRect) {
        self.id = id
        url = link.url
        asset = link.asset
        self.frame = frame
        self.sourceStart = sourceStart
        self.duration = duration
        fileDuration = link.rangeEnd
        state = .ready
        hasNativeAudio = true
        kind = .audio
        audio = LinkedAudio(asset: link.asset, url: link.url, zero: sourceStart,
                            rangeStart: link.rangeStart, rangeEnd: link.rangeEnd)
        setupLayer()
        styleAsAudio()
        syncLayer()
        relayout()
    }

    private func styleAsAudio() {
        layer.backgroundColor = NSColor(calibratedRed: 0.09, green: 0.22, blue: 0.16, alpha: 1).cgColor
    }

    private func setupLayer() {
        layer.backgroundColor = NSColor(white: 0.17, alpha: 1).cgColor
        layer.contentsGravity = .resizeAspectFill
        layer.masksToBounds = true
        layer.minificationFilter = .trilinear
        layer.magnificationFilter = .linear
        layer.actions = ["contents": NSNull(), "position": NSNull(), "bounds": NSNull(),
                         "backgroundColor": NSNull(), "sublayers": NSNull(), "cornerRadius": NSNull(),
                         "borderWidth": NSNull()]
    }

    /// Split the clip at `t` (seconds within the clip). This clip becomes the left
    /// piece, and the newly created right piece is returned.
    func split(at t: Double) -> CanvasItem? {
        guard state == .ready, t > 0, t < duration else { return nil }
        let rightFrame = CGRect(x: frame.minX + Timeline.width(forSeconds: t), y: frame.minY,
                                width: Timeline.width(forSeconds: duration - t), height: frame.height)
        let right = CanvasItem(pieceOf: self, sourceStart: sourceStart + t,
                               duration: duration - t, frame: rightFrame)
        audioFadeOutSeconds = nil
        duration = t
        frame.size.width = Timeline.width(forSeconds: t)
        relayout()
        return right
    }

    /// Restore state from undo/redo history.
    func restore(sourceStart newStart: Double, duration newDuration: Double, frame newFrame: CGRect) {
        sourceStart = newStart
        duration = newDuration
        frame = newFrame
        relayout()
    }

    /// Edge trim: sets a new source range and left-edge X coordinate.
    func trim(sourceStart newStart: Double, duration newDuration: Double, minX: CGFloat) {
        // Left edge moved — clip time 0 now points to a different file timestamp; keep audio synced.
        audio = audio?.shifted(by: newStart - sourceStart)
        sourceStart = newStart
        duration = newDuration
        frame = CGRect(x: minX, y: frame.minY,
                       width: Timeline.width(forSeconds: newDuration), height: frame.height)
        relayout() // tile timestamps and waveform shifted even if width stayed the same
    }

    func load(skipPoster: Bool = false) async {
        if kind == .audio { await loadAudioFile(); return }
        do {
            let cmDuration = try await asset.load(.duration)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let (natural, transform) = try await track.load(.naturalSize, .preferredTransform)
            let rotated = CGRect(origin: .zero, size: natural).applying(transform)
            let size = CGSize(width: abs(rotated.width), height: abs(rotated.height))

            duration = cmDuration.seconds.isFinite ? cmDuration.seconds : 0
            fileDuration = duration
            aspect = size.width / max(size.height, 1)

            if !skipPoster {
                // Poster is a single small frame, also used as placeholder for unloaded tiles.
                let generator = AVAssetImageGenerator(asset: asset)
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: 480, height: 200)
                let time = CMTime(seconds: min(1, duration * 0.1), preferredTimescale: 600)
                let (image, _) = try await generator.image(at: time)
                poster = image
                layer.contents = image
            }
            state = .ready
            if (try? await asset.loadTracks(withMediaType: .audio).first) != nil {
                hasNativeAudio = true
                audio = LinkedAudio(asset: asset, url: url, zero: 0, rangeStart: 0, rangeEnd: duration)
                // Audio sits in a separate strip below the video: clip grows by 50%, video keeps its height.
                if frame.height == Timeline.defaultClipHeight {
                    frame.size.height = Timeline.defaultClipHeight * 1.5
                }
            }

            // Width = duration: one grid dot per second. Left edge stays fixed.
            frame.size.width = Timeline.width(forSeconds: max(duration, 0.1))
            relayout()
        } catch {
            state = .failed
            layer.backgroundColor = NSColor(calibratedRed: 0.35, green: 0.12, blue: 0.12, alpha: 1).cgColor
        }
    }

    private func loadAudioFile() async {
        do {
            let cmDuration = try await asset.load(.duration)
            guard try await asset.loadTracks(withMediaType: .audio).first != nil else {
                throw CocoaError(.fileReadCorruptFile)
            }
            duration = cmDuration.seconds.isFinite ? cmDuration.seconds : 0
            fileDuration = duration
            hasNativeAudio = true
            audio = LinkedAudio(asset: asset, url: url, zero: 0, rangeStart: 0, rangeEnd: duration)
            state = .ready
            // Width = duration, matching video clips.
            frame.size.width = Timeline.width(forSeconds: max(duration, 0.1))
            relayout()
        } catch {
            state = .failed
            layer.backgroundColor = NSColor(calibratedRed: 0.35, green: 0.12, blue: 0.12, alpha: 1).cgColor
        }
    }

    // MARK: - Filmstrip

    /// Height of the audio strip at the bottom of the clip: one-third of the clip for video
    /// with audio (half the video height, matching a detached audio clip); full height for audio clips.
    var audioStripHeight: CGFloat {
        if isAudio { return frame.height }
        return audibleRange == nil ? 0 : (frame.height / 3).rounded()
    }

    /// Height of the video filmstrip region.
    private var videoHeight: CGFloat { max(frame.height - audioStripHeight, 1) }

    private var tileWidth: CGFloat {
        max(videoHeight * aspect, frame.width / CGFloat(Self.maxTiles), 1)
    }

    /// Rebuild the filmstrip and audio strip (after resize, trim, split, or undo).
    func relayout() {
        layoutFilmstrip()
        layoutAudio()
    }

    /// Audio strip: dark full-width background with waveform wherever audio is present.
    func layoutAudio() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard state == .ready, let link = audio, let range = audibleRange else {
            audioBackground.isHidden = true
            waveLayer.isHidden = true
            videoBackground.isHidden = true
            if state == .ready, kind == .video { layer.backgroundColor = Self.videoColor }
            return
        }
        if audioBackground.superlayer == nil {
            let quiet: [String: CAAction] = ["position": NSNull(), "bounds": NSNull(), "hidden": NSNull(), "path": NSNull()]
            audioBackground.actions = quiet
            videoBackground.actions = quiet
            waveLayer.actions = quiet
            videoBackground.zPosition = -1 // behind filmstrip tiles
            audioBackground.zPosition = 1  // above tiles
            waveLayer.zPosition = 2
            videoBackground.backgroundColor = Self.videoColor
            audioBackground.backgroundColor = NSColor(calibratedRed: 0.07, green: 0.16, blue: 0.12, alpha: 1).cgColor
            waveLayer.fillColor = NSColor(calibratedRed: 0.42, green: 0.86, blue: 0.58, alpha: 0.9).cgColor
            layer.addSublayer(videoBackground)
            layer.addSublayer(audioBackground)
            layer.addSublayer(waveLayer)
        }
        // For video with audio, the clip container itself is transparent: video and audio are two
        // sections separated by a gap, sharing the clip's 4 rounded corners (detached clips have their own 4).
        if kind == .video { layer.backgroundColor = NSColor.clear.cgColor }
        waveLayer.isHidden = false
        positionAudioStrip()

        let strip = audioStripHeight
        if let peaks = WaveformCache.shared.peaks(for: link.url) {
            let inset = isAudio ? 2 : strip * Self.gapShare + 1 // keep waveform clear of the gap
            let area = CGRect(x: Timeline.width(forSeconds: range.lowerBound), y: frame.height - strip + inset,
                              width: Timeline.width(forSeconds: range.upperBound - range.lowerBound),
                              height: max(strip - inset - 2, 1))
            waveLayer.path = WaveformCache.path(peaks: peaks, zero: link.zero, local: range, in: area)
        } else {
            waveLayer.path = nil
            WaveformCache.shared.request(link.url) { [weak self] in self?.layoutAudio() }
        }
    }

    private static let videoColor = NSColor(white: 0.17, alpha: 1).cgColor
    /// Gap between video and audio, capped at this fraction of the audio strip height.
    private static let gapShare: CGFloat = 0.12
    /// Gap in world units; updated by the canvas to stay ~2 points on screen.
    private var audioGap: CGFloat = 2

    /// Divider thickness between filmstrip tiles, in world units.
    private var hairline: CGFloat = 0.5
    /// Last known canvas screen scale (for constant-screen-thickness overlays).
    private var screenScale: CGFloat = 1

    /// Clip layers live in world space and scale with zoom — recalculate tile dividers
    /// so their screen thickness stays constant.
    func setScreenScale(_ scale: CGFloat) {
        let safeScale = max(scale, 0.0001)
        let newHairline = 0.5 / safeScale
        guard abs(newHairline - hairline) > 0.00001 else { return }
        hairline = newHairline
        screenScale = safeScale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for tile in tiles { tile.borderWidth = newHairline }
        CATransaction.commit()
        if transcriptionProgress != nil {
            layoutTranscriptionOverlay(animated: false)
        }
    }

    func setAudioGap(_ gap: CGFloat) {
        guard abs(gap - audioGap) > 0.001 else { return }
        audioGap = gap
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        positionAudioStrip()
        CATransaction.commit()
    }

    /// Update layer frames only (cheap — called on every zoom step).
    private func positionAudioStrip() {
        guard audioBackground.superlayer != nil, state == .ready, audibleRange != nil else { return }
        let strip = audioStripHeight
        let videoBottom = frame.height - strip
        let gap = isAudio ? 0 : min(audioGap, strip * Self.gapShare)
        audioBackground.isHidden = isAudio // audio clips use the clip layer itself as background
        audioBackground.frame = CGRect(x: 0, y: videoBottom + gap, width: frame.width, height: strip - gap)
        videoBackground.isHidden = isAudio
        videoBackground.frame = CGRect(x: 0, y: 0, width: frame.width, height: videoBottom)
        waveLayer.frame = CGRect(x: 0, y: 0, width: frame.width, height: frame.height)
    }

    private func layoutFilmstrip() {
        guard state == .ready, duration > 0, kind == .video else { return }
        let tw = tileWidth
        let count = max(1, Int((frame.width / tw).rounded(.up)))

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        while tiles.count < count {
            let tile = CALayer()
            tile.contentsGravity = .resizeAspectFill
            tile.masksToBounds = true
            tile.minificationFilter = .trilinear
            tile.actions = ["contents": NSNull(), "position": NSNull(), "bounds": NSNull(), "borderWidth": NSNull()]
            // Thin divider between frames (constant screen thickness, see setScreenScale).
            tile.borderWidth = hairline
            tile.borderColor = NSColor(white: 0, alpha: 0.35).cgColor
            layer.addSublayer(tile)
            tiles.append(tile)
        }
        while tiles.count > count { tiles.removeLast().removeFromSuperlayer() }

        tileKeys = (0..<count).map { i in
            let local = min(Double(CGFloat(i) * tw / Timeline.secondWidth), max(duration - 0.001, 0))
            return Int64(((sourceStart + local) * 1000).rounded())
        }
        for (i, tile) in tiles.enumerated() {
            tile.frame = CGRect(x: CGFloat(i) * tw, y: 0, width: tw, height: videoHeight)
            tile.contents = image(forKey: tileKeys[i])
        }
        layer.contents = nil
        CATransaction.commit()
    }

    /// Exact thumbnail, or the nearest earlier cached frame / poster while loading.
    private func image(forKey key: Int64) -> CGImage? {
        if let exact = thumbs[key] { return exact }
        let earlier = thumbs.keys.filter { $0 <= key }.max()
        return earlier.flatMap { thumbs[$0] } ?? poster
    }

    /// Load thumbnails for tiles intersecting `visible` (world coordinates),
    /// prioritizing tiles closest to the viewport center. Off-screen tiles are not decoded.
    func requestFilmstrip(visible: CGRect) {
        guard state == .ready, kind == .video, !tiles.isEmpty else { return }
        let tw = tileWidth
        let center = visible.midX
        var wanted: [(Int64, CGFloat)] = []
        for (i, key) in tileKeys.enumerated() {
            let r = CGRect(x: frame.minX + CGFloat(i) * tw, y: frame.minY, width: tw, height: frame.height)
            guard r.intersects(visible) else { continue }
            wanted.append((key, abs(r.midX - center)))
        }
        visibleKeys = Set(wanted.map(\.0))
        pending = wanted.sorted { $0.1 < $1.1 }.map(\.0).filter { thumbs[$0] == nil }
        if worker == nil, !pending.isEmpty {
            worker = Task { [weak self] in await self?.drainFilmstrip() }
        }
    }

    /// Cancel in-flight filmstrip decoding without discarding assets (used for undoable deletes).
    func cancelFilmstrip() {
        pending.removeAll()
        worker?.cancel()
        worker = nil
    }

    /// Tear down all UI layers and return AVFoundation handles so the caller can cancel and release them off the main thread.
    func prepareForTeardown() -> [AnyObject] {
        pending.removeAll()
        worker?.cancel()
        worker = nil

        var avHandles: [AnyObject] = []
        if let gen = _stripGenerator {
            avHandles.append(gen)
            _stripGenerator = nil
        }
        if !isTimeline {
            avHandles.append(asset)
            if let a = audio?.asset, a !== asset {
                avHandles.append(a)
            }
        }

        audio = nil
        thumbs.removeAll()
        thumbOrder.removeAll()
        poster = nil
        visibleKeys.removeAll()
        transcriptionProgress = nil
        for tile in tiles {
            tile.contents = nil
            tile.removeFromSuperlayer()
        }
        tiles.removeAll()
        tileKeys.removeAll()
        layer.contents = nil
        layer.removeFromSuperlayer()
        return avHandles
    }

    private func drainFilmstrip() async {
        defer { worker = nil }
        let generator = ensureStripGenerator()
        while !pending.isEmpty {
            guard !Task.isCancelled else { break }
            let key = pending.removeFirst()
            guard thumbs[key] == nil else { continue }
            let time = CMTime(value: key, timescale: 1000)
            if let (image, _) = try? await generator.image(at: time) {
                guard !Task.isCancelled else { break }
                store(image, for: key)
            }
        }
    }

    private func store(_ thumb: CGImage, for key: Int64) {
        thumbs[key] = thumb
        thumbOrder.append(key)
        // Evict the oldest off-screen thumbnails.
        var i = 0
        while thumbs.count > Self.thumbBudget, i < thumbOrder.count {
            let old = thumbOrder[i]
            if visibleKeys.contains(old) { i += 1; continue }
            thumbs.removeValue(forKey: old)
            thumbOrder.remove(at: i)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, tile) in tiles.enumerated() where tileKeys[i] >= key {
            tile.contents = image(forKey: tileKeys[i])
        }
        CATransaction.commit()
    }

    private func ensureTranscriptionOverlayLayers() {
        guard transcriptionFillLayer == nil else { return }

        let fill = CAGradientLayer()
        fill.zPosition = 50
        fill.startPoint = CGPoint(x: 0, y: 0.5)
        fill.endPoint = CGPoint(x: 1, y: 0.5)
        fill.colors = [
            NSColor(calibratedRed: 0.16, green: 0.84, blue: 0.78, alpha: 0.12).cgColor,
            NSColor(calibratedRed: 0.16, green: 0.84, blue: 0.78, alpha: 0.36).cgColor,
        ]
        fill.isHidden = true

        let edge = CALayer()
        edge.zPosition = 51
        edge.backgroundColor = NSColor(calibratedRed: 0.22, green: 0.94, blue: 0.88, alpha: 0.95).cgColor
        edge.shadowColor = NSColor(calibratedRed: 0.22, green: 0.94, blue: 0.88, alpha: 1.0).cgColor
        edge.shadowOpacity = 0.85
        edge.shadowOffset = .zero
        edge.isHidden = true

        let bar = CALayer()
        bar.zPosition = 52
        bar.backgroundColor = NSColor(calibratedRed: 0.22, green: 0.94, blue: 0.88, alpha: 0.95).cgColor
        bar.isHidden = true

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.addSublayer(fill)
        layer.addSublayer(edge)
        layer.addSublayer(bar)
        CATransaction.commit()

        transcriptionFillLayer = fill
        transcriptionEdgeLayer = edge
        transcriptionBarLayer = bar
    }

    private func updateTranscriptionOverlay() {
        guard transcriptionProgress != nil else {
            guard let fill = transcriptionFillLayer,
                  let edge = transcriptionEdgeLayer,
                  let bar = transcriptionBarLayer else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            fill.isHidden = true
            edge.isHidden = true
            bar.isHidden = true
            CATransaction.commit()
            return
        }

        ensureTranscriptionOverlayLayers()
        let wasHidden = transcriptionFillLayer?.isHidden ?? true
        if wasHidden {
            layoutTranscriptionOverlay(animated: false)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            transcriptionFillLayer?.isHidden = false
            transcriptionEdgeLayer?.isHidden = false
            transcriptionBarLayer?.isHidden = false
            CATransaction.commit()
        } else {
            layoutTranscriptionOverlay(animated: true)
        }
    }

    private func layoutTranscriptionOverlay(animated: Bool) {
        guard let progress = transcriptionProgress,
              let fill = transcriptionFillLayer,
              let edge = transcriptionEdgeLayer,
              let bar = transcriptionBarLayer else { return }

        let clamped = CGFloat(max(0.0, min(1.0, progress)))
        let b = layer.bounds
        let fillWidth = b.width * clamped
        let safeScale = max(screenScale, 0.0001)
        let edgeWidth = max(2.0 / safeScale, 1.5)
        let barHeight = max(3.0 / safeScale, 2.0)

        CATransaction.begin()
        if animated {
            CATransaction.setAnimationDuration(0.15)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        } else {
            CATransaction.setDisableActions(true)
        }
        fill.frame = CGRect(x: 0, y: 0, width: fillWidth, height: b.height)
        edge.frame = CGRect(x: max(0, fillWidth - edgeWidth), y: 0, width: edgeWidth, height: b.height)
        edge.shadowRadius = 6.0 / safeScale
        bar.frame = CGRect(x: 0, y: b.height - barHeight, width: fillWidth, height: barHeight)
        CATransaction.commit()
    }

    private func syncLayer() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.frame = visualFrame
        CATransaction.commit()
        if transcriptionProgress != nil {
            layoutTranscriptionOverlay(animated: false)
        }
    }
}

/// Canvas time scale: grid dots are spaced `secondWidth` world units apart,
/// and the distance between adjacent dots is exactly one second of video.
enum Timeline {
    static let secondWidth: CGFloat = 16
    /// Default height of a newly imported clip (grid units × secondWidth). Resizable from top/bottom edges.
    static let defaultClipHeight: CGFloat = secondWidth * 6
    static let minClipHeight: CGFloat = secondWidth

    static func width(forSeconds s: Double) -> CGFloat { CGFloat(s) * secondWidth }
    static func seconds(forWidth w: CGFloat) -> Double { Double(w / secondWidth) }

    /// Snap to the nearest grid dot.
    static func snap(_ v: CGFloat) -> CGFloat { (v / secondWidth).rounded() * secondWidth }
    static func snap(_ p: CGPoint) -> CGPoint { CGPoint(x: snap(p.x), y: snap(p.y)) }

    /// Snap to the nearest frame boundary at frame rate `fps`.
    static func snapToFrame(_ x: CGFloat, fps: Double) -> CGFloat {
        let frameWidth = secondWidth / CGFloat(fps)
        return (x / frameWidth).rounded() * frameWidth
    }
}

func formatTime(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "0:00" }
    let total = Int(seconds.rounded(.down))
    let h = total / 3600, m = (total % 3600) / 60, s = total % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
}
