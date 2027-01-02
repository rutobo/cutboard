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

    // MARK: Filmstrip & LOD state

    enum RenderLOD: Equatable {
        case offscreen  // outside visible world rect (+ margin)
        case overview   // LOD 0: screenW < 24 || screenH < 14 — solid rect, 0 tiles, 0 waveform, 0 decode
        case poster     // LOD 1: screenW < 100 || screenH < 28 — single poster image on layer/videoBackground, 0 tiles, flat audio strip
        case detailed   // LOD 2: working zoom — viewport-only filmstrip tiles + waveform
    }

    private(set) var currentLOD: RenderLOD = .offscreen
    private var lastSyncedScale: CGFloat = -1
    private var visibleTileSlice: Range<Int> = 0..<0
    private var tileScreenStepWorld: CGFloat = 0
    private var lastTileLayoutDirty = true

    private struct WaveformRenderKey: Equatable {
        let url: URL
        let width: CGFloat
        let height: CGFloat
        let zero: Double
        let rangeStart: Double
        let rangeEnd: Double
    }
    private var waveformRenderKey: WaveformRenderKey?
    private var waveformRequestedURL: URL?

    private var poster: CGImage?
    private var tiles: [CALayer] = []
    private var tileKeys: [Int64] = []          // tile frame timestamp in file, ms
    private var thumbs: [Int64: CGImage] = [:]
    private var thumbOrder: [Int64] = []        // load order for cache eviction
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
    init(id: UUID = UUID(), url: URL, origin: CGPoint, asset: AVURLAsset? = nil) {
        self.id = id
        self.url = url
        self.asset = asset ?? AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        // Placeholder 10-second width until duration is loaded.
        self.frame = CGRect(origin: origin,
                            size: CGSize(width: Timeline.width(forSeconds: 10), height: Timeline.defaultClipHeight))
        setupLayer()
        syncLayer()
    }

    /// Audio file (mp3, wav, m4a…) — starts as an audio clip. Duration is loaded in `load()`.
    init(id: UUID = UUID(), audioFileAt url: URL, origin: CGPoint, asset: AVURLAsset? = nil) {
        self.id = id
        self.url = url
        self.asset = asset ?? AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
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
        subtitles = (audioMode == .mute) ? [] : donor.subtitles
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
        layer.backgroundColor = Self.audioColor
    }

    private func setupLayer() {
        layer.backgroundColor = Self.videoColor
        layer.contentsGravity = .resizeAspectFill
        layer.masksToBounds = true
        layer.minificationFilter = .trilinear
        layer.magnificationFilter = .linear
        layer.actions = ["contents": NSNull(), "position": NSNull(), "bounds": NSNull(),
                         "backgroundColor": NSNull(), "sublayers": NSNull(), "cornerRadius": NSNull(),
                         "maskedCorners": NSNull(), "borderWidth": NSNull(), "hidden": NSNull(),
                         "zPosition": NSNull()]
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
                MediaCache.shared.savePoster(image, for: url, timeMs: nil)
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

    /// Synchronously apply pre-probed media metadata (used by parallel project loading).
    /// Avoids spawning per-clip `AVAsset` async calls or eager waveform/filmstrip work.
    @MainActor
    func applyPreloadedMetadata(duration: Double, aspect: CGFloat, hasVideo: Bool, hasAudio: Bool) {
        let safeDuration = duration.isFinite ? max(duration, 0) : 0
        if kind == .audio {
            guard hasAudio else {
                state = .failed
                layer.backgroundColor = NSColor(calibratedRed: 0.35, green: 0.12, blue: 0.12, alpha: 1).cgColor
                return
            }
            self.duration = safeDuration
            self.fileDuration = safeDuration
            self.hasNativeAudio = true
            self.audio = LinkedAudio(asset: asset, url: url, zero: 0, rangeStart: 0, rangeEnd: safeDuration)
            self.state = .ready
            self.frame.size.width = Timeline.width(forSeconds: max(safeDuration, 0.1))
            relayout()
            return
        }

        guard hasVideo else {
            state = .failed
            layer.backgroundColor = NSColor(calibratedRed: 0.35, green: 0.12, blue: 0.12, alpha: 1).cgColor
            return
        }
        self.duration = safeDuration
        self.fileDuration = safeDuration
        self.aspect = (aspect.isFinite && aspect > 0) ? aspect : (16.0 / 9.0)
        self.state = .ready
        if hasAudio {
            self.hasNativeAudio = true
            self.audio = LinkedAudio(asset: asset, url: url, zero: 0, rangeStart: 0, rangeEnd: safeDuration)
            if frame.height == Timeline.defaultClipHeight {
                frame.size.height = Timeline.defaultClipHeight * 1.5
            }
        } else {
            self.hasNativeAudio = false
            self.audio = nil
        }
        self.frame.size.width = Timeline.width(forSeconds: max(safeDuration, 0.1))
        relayout()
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

    /// Invalidate cached tile/waveform geometry after resize, trim, split, restore, or audio change.
    /// Does NOT eagerly create tile layers or request waveforms for off-screen/unviewed clips;
    /// `syncViewport` populates visible items on the next overlay/filmstrip pass.
    func relayout() {
        visibleTileSlice = 0..<0
        tileScreenStepWorld = 0
        lastTileLayoutDirty = true
        waveformRenderKey = nil

        guard currentLOD != .offscreen else { return }
        layoutAudio()
    }

    private func ensureAudioLayers() {
        guard audioBackground.superlayer == nil else { return }
        let quiet: [String: CAAction] = [
            "position": NSNull(), "bounds": NSNull(), "hidden": NSNull(),
            "path": NSNull(), "contents": NSNull(), "backgroundColor": NSNull()
        ]
        audioBackground.actions = quiet
        videoBackground.actions = quiet
        waveLayer.actions = quiet
        videoBackground.zPosition = -1 // behind filmstrip tiles
        audioBackground.zPosition = 1  // above tiles
        waveLayer.zPosition = 2
        videoBackground.backgroundColor = Self.videoColor
        videoBackground.contentsGravity = .resizeAspectFill
        videoBackground.masksToBounds = true
        videoBackground.minificationFilter = .trilinear
        videoBackground.magnificationFilter = .linear
        audioBackground.backgroundColor = NSColor(calibratedRed: 0.07, green: 0.16, blue: 0.12, alpha: 1).cgColor
        waveLayer.fillColor = NSColor(calibratedRed: 0.42, green: 0.86, blue: 0.58, alpha: 0.9).cgColor
        layer.addSublayer(videoBackground)
        layer.addSublayer(audioBackground)
        layer.addSublayer(waveLayer)
    }

    /// Update audio strip layout for already-visible clips without eagerly scheduling background waveform decodes.
    func layoutAudio() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard state == .ready, let link = audio, let range = audibleRange else {
            audioBackground.isHidden = true
            waveLayer.isHidden = true
            videoBackground.isHidden = true
            waveformRenderKey = nil
            if state == .ready, kind == .video { layer.backgroundColor = Self.videoColor }
            return
        }
        guard currentLOD != .offscreen else { return }
        ensureAudioLayers()
        if kind == .video { layer.backgroundColor = NSColor.clear.cgColor }
        positionAudioStrip()

        if currentLOD == .detailed && !waveLayer.isHidden {
            let key = WaveformRenderKey(
                url: link.url,
                width: frame.width,
                height: frame.height,
                zero: link.zero,
                rangeStart: range.lowerBound,
                rangeEnd: range.upperBound
            )
            if let peaks = WaveformCache.shared.peaks(for: link.url) {
                applyWaveformPath(peaks: peaks, link: link, range: range, key: key)
            } else {
                waveLayer.path = nil
                waveformRenderKey = nil
            }
        }
    }

    private func applyWaveformPath(peaks: [Float], link: LinkedAudio, range: ClosedRange<Double>, key: WaveformRenderKey) {
        let strip = audioStripHeight
        let inset = isAudio ? 2 : strip * Self.gapShare + 1 // keep waveform clear of the gap
        let area = CGRect(x: Timeline.width(forSeconds: range.lowerBound), y: frame.height - strip + inset,
                          width: Timeline.width(forSeconds: range.upperBound - range.lowerBound),
                          height: max(strip - inset - 2, 1))
        waveLayer.path = WaveformCache.path(peaks: peaks, zero: link.zero, local: range, in: area)
        waveformRenderKey = key
    }

    private func syncWaveform(link: LinkedAudio, range: ClosedRange<Double>) {
        let key = WaveformRenderKey(
            url: link.url,
            width: frame.width,
            height: frame.height,
            zero: link.zero,
            rangeStart: range.lowerBound,
            rangeEnd: range.upperBound
        )
        if waveformRenderKey == key, waveLayer.path != nil { return }
        if let peaks = WaveformCache.shared.peaks(for: link.url) {
            applyWaveformPath(peaks: peaks, link: link, range: range, key: key)
        } else {
            waveLayer.path = nil
            waveformRenderKey = nil
            if waveformRequestedURL != link.url {
                waveformRequestedURL = link.url
                let requestedURL = link.url
                WaveformCache.shared.request(requestedURL) { [weak self] in
                    self?.waveformDidLoad(for: requestedURL)
                }
            }
        }
    }

    private func waveformDidLoad(for url: URL) {
        if waveformRequestedURL == url {
            waveformRequestedURL = nil
        }
        guard state == .ready,
              currentLOD == .detailed,
              !waveLayer.isHidden,
              let link = audio,
              link.url == url,
              let range = audibleRange,
              let peaks = WaveformCache.shared.peaks(for: link.url) else {
            return
        }
        let key = WaveformRenderKey(
            url: link.url,
            width: frame.width,
            height: frame.height,
            zero: link.zero,
            rangeStart: range.lowerBound,
            rangeEnd: range.upperBound
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyWaveformPath(peaks: peaks, link: link, range: range, key: key)
        CATransaction.commit()
    }

    private static let videoColor = NSColor(white: 0.17, alpha: 1).cgColor
    private static let audioColor = NSColor(calibratedRed: 0.09, green: 0.22, blue: 0.16, alpha: 1).cgColor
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

    private func clearFilmstripTiles() {
        if !tiles.isEmpty {
            for tile in tiles {
                tile.contents = nil
                tile.removeFromSuperlayer()
            }
            tiles.removeAll()
        }
        tileKeys.removeAll()
        visibleKeys.removeAll()
        visibleTileSlice = 0..<0
        tileScreenStepWorld = 0
        lastTileLayoutDirty = true
    }

    private func firstCachedThumb() -> CGImage? {
        if let firstKey = thumbOrder.first, let img = thumbs[firstKey] {
            return img
        }
        return thumbs.values.first
    }

    /// Viewport-aware Level of Detail (LOD) and viewport-only filmstrip tiling.
    ///
    /// Returns decode requests for the global `FilmstripScheduler` when `collectRequests` is true.
    func syncViewport(
        visibleWorld: CGRect,
        scale: CGFloat,
        cornerRadius: CGFloat,
        maskedCorners: CACornerMask,
        collectRequests: Bool = true
    ) -> [FilmstripScheduler.Request] {
        let isVisible = visualFrame.intersects(visibleWorld)

        if isTimeline {
            if isVisible {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                if abs(layer.cornerRadius - cornerRadius) > 0.001 {
                    layer.cornerRadius = cornerRadius
                }
                if layer.maskedCorners != maskedCorners {
                    layer.maskedCorners = maskedCorners
                }
                setScreenScale(scale)
                CATransaction.commit()
                currentLOD = .detailed
                lastSyncedScale = scale
            } else {
                currentLOD = .offscreen
            }
            return []
        }

        guard state == .ready else {
            if isVisible {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                if abs(layer.cornerRadius - cornerRadius) > 0.001 {
                    layer.cornerRadius = cornerRadius
                }
                if layer.maskedCorners != maskedCorners {
                    layer.maskedCorners = maskedCorners
                }
                setScreenScale(scale)
                CATransaction.commit()
                currentLOD = .overview
                lastSyncedScale = scale
            } else {
                currentLOD = .offscreen
            }
            return []
        }

        if !isVisible {
            guard currentLOD != .offscreen else { return [] }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            clearFilmstripTiles()
            waveLayer.isHidden = true
            audioBackground.isHidden = true
            videoBackground.isHidden = true
            videoBackground.contents = nil
            layer.contents = nil
            CATransaction.commit()
            currentLOD = .offscreen
            return []
        }

        let safeScale = max(scale, 0.0001)
        let screenW = frame.width * safeScale
        let screenH = frame.height * safeScale

        let targetLOD: RenderLOD
        if screenW < 24 || screenH < 14 {
            targetLOD = .overview
        } else if screenW < 100 || screenH < 28 {
            targetLOD = .poster
        } else {
            targetLOD = .detailed
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        if abs(layer.cornerRadius - cornerRadius) > 0.001 {
            layer.cornerRadius = cornerRadius
        }
        if layer.maskedCorners != maskedCorners {
            layer.maskedCorners = maskedCorners
        }
        setAudioGap(2 / safeScale)
        setScreenScale(safeScale)

        switch targetLOD {
        case .offscreen:
            return []

        case .overview:
            clearFilmstripTiles()
            waveLayer.isHidden = true
            videoBackground.contents = nil
            layer.contents = nil
            if kind == .audio {
                audioBackground.isHidden = true
                videoBackground.isHidden = true
                layer.backgroundColor = Self.audioColor
            } else if audibleRange != nil, audioStripHeight * safeScale >= 4 {
                ensureAudioLayers()
                layer.backgroundColor = NSColor.clear.cgColor
                positionAudioStrip()
            } else {
                audioBackground.isHidden = true
                videoBackground.isHidden = true
                layer.backgroundColor = Self.videoColor
            }
            currentLOD = .overview
            lastSyncedScale = safeScale
            return []

        case .poster:
            clearFilmstripTiles()
            waveLayer.isHidden = true
            if kind == .audio {
                audioBackground.isHidden = true
                videoBackground.isHidden = true
                layer.contents = nil
                layer.backgroundColor = Self.audioColor
                currentLOD = .poster
                lastSyncedScale = safeScale
                return []
            }

            let posterImage = poster ?? firstCachedThumb()
            if audibleRange != nil {
                ensureAudioLayers()
                layer.backgroundColor = NSColor.clear.cgColor
                positionAudioStrip()
                layer.contents = nil
                videoBackground.contents = posterImage
            } else {
                audioBackground.isHidden = true
                videoBackground.isHidden = true
                videoBackground.contents = nil
                layer.backgroundColor = Self.videoColor
                layer.contents = posterImage
            }

            currentLOD = .poster
            lastSyncedScale = safeScale

            if collectRequests, poster == nil, duration > 0 {
                let offsetSec = min(1.0, duration * 0.1)
                let keyMs = Int64(((sourceStart + offsetSec) * 1000).rounded())
                return [
                    FilmstripScheduler.Request(
                        item: self,
                        keyMs: keyMs,
                        isPoster: true,
                        distanceFromCenter: abs(frame.midX - visibleWorld.midX)
                    )
                ]
            }
            return []

        case .detailed:
            if let link = audio, let range = audibleRange {
                ensureAudioLayers()
                layer.backgroundColor = (kind == .video) ? NSColor.clear.cgColor : Self.audioColor
                positionAudioStrip()
                if screenW >= 48, audioStripHeight * safeScale >= 10 {
                    waveLayer.isHidden = false
                    syncWaveform(link: link, range: range)
                } else {
                    waveLayer.isHidden = true
                }
            } else {
                audioBackground.isHidden = true
                waveLayer.isHidden = true
                videoBackground.isHidden = true
                videoBackground.contents = nil
                if kind == .video { layer.backgroundColor = Self.videoColor }
            }

            guard kind == .video, duration > 0 else {
                currentLOD = .detailed
                lastSyncedScale = safeScale
                return []
            }

            let minScreenTileW: CGFloat = 28
            let minWorldTileW = minScreenTileW / safeScale
            let tw = max(videoHeight * aspect, minWorldTileW, frame.width / CGFloat(Self.maxTiles), 1)
            let totalCount = max(1, Int((frame.width / tw).rounded(.up)))
            let startIdx = max(0, Int(floor((visibleWorld.minX - frame.minX) / tw)))
            let endIdx = min(totalCount, Int(ceil((visibleWorld.maxX - frame.minX) / tw)))

            guard startIdx < endIdx else {
                clearFilmstripTiles()
                currentLOD = .detailed
                lastSyncedScale = safeScale
                return []
            }

            let newSlice = startIdx..<endIdx
            let count = newSlice.count
            let needsTileRebuild = currentLOD != .detailed
                || visibleTileSlice != newSlice
                || abs(tw - tileScreenStepWorld) > 0.001
                || lastTileLayoutDirty
                || tiles.count != count

            if needsTileRebuild {
                while tiles.count < count {
                    let tile = CALayer()
                    tile.contentsGravity = .resizeAspectFill
                    tile.masksToBounds = true
                    tile.minificationFilter = .trilinear
                    tile.actions = ["contents": NSNull(), "position": NSNull(), "bounds": NSNull(), "borderWidth": NSNull()]
                    tile.borderWidth = hairline
                    tile.borderColor = NSColor(white: 0, alpha: 0.35).cgColor
                    layer.addSublayer(tile)
                    tiles.append(tile)
                }
                while tiles.count > count {
                    let removed = tiles.removeLast()
                    removed.contents = nil
                    removed.removeFromSuperlayer()
                }

                tileKeys.removeAll(keepingCapacity: true)
                let vHeight = videoHeight
                for k in 0..<count {
                    let idx = startIdx + k
                    let x = CGFloat(idx) * tw
                    let w = min(tw, max(frame.width - x, 1))
                    let local = min(Double(x / Timeline.secondWidth), max(duration - 0.001, 0))
                    let key = Int64(((sourceStart + local) * 1000).rounded())
                    tileKeys.append(key)

                    let tile = tiles[k]
                    tile.frame = CGRect(x: x, y: 0, width: w, height: vHeight)
                    tile.borderWidth = hairline
                    tile.contents = image(forKey: key)
                }
                videoBackground.contents = nil
                layer.contents = nil
                visibleTileSlice = newSlice
                tileScreenStepWorld = tw
                lastTileLayoutDirty = false
                visibleKeys = Set(tileKeys)
            }

            currentLOD = .detailed
            lastSyncedScale = safeScale

            guard collectRequests else { return [] }

            var requests: [FilmstripScheduler.Request] = []
            let needsQuickPoster = poster == nil && tileKeys.allSatisfy { thumbs[$0] == nil }
            var markedPoster = false
            for (k, key) in tileKeys.enumerated() where thumbs[key] == nil {
                let idx = startIdx + k
                let x = CGFloat(idx) * tw
                let w = min(tw, max(frame.width - x, 1))
                let tileCenterWorldX = frame.minX + x + w * 0.5
                let isQuickPoster = needsQuickPoster && !markedPoster
                if isQuickPoster { markedPoster = true }
                requests.append(FilmstripScheduler.Request(
                    item: self,
                    keyMs: key,
                    isPoster: isQuickPoster,
                    distanceFromCenter: abs(tileCenterWorldX - visibleWorld.midX)
                ))
            }
            return requests
        }
    }

    /// Exact thumbnail, or the nearest earlier cached frame / poster while loading.
    private func image(forKey key: Int64) -> CGImage? {
        if let exact = thumbs[key] { return exact }
        let earlier = thumbs.keys.filter { $0 <= key }.max()
        return earlier.flatMap { thumbs[$0] } ?? poster
    }

    /// Decode a single frame on behalf of `FilmstripScheduler`.
    func decodeFrame(keyMs: Int64, isPoster: Bool) async {
        guard state == .ready, kind == .video else { return }
        if isPoster, poster != nil, thumbs[keyMs] != nil { return }
        if !isPoster, thumbs[keyMs] != nil { return }

        let posterCacheTimeMs: Int64? = (sourceStart < 0.05) ? nil : keyMs
        let mediaURL = url

        if isPoster {
            let cachedImage = await Task.detached(priority: .userInitiated) {
                MediaCache.shared.loadPoster(for: mediaURL, timeMs: posterCacheTimeMs)
            }.value
            guard !Task.isCancelled else { return }
            if let cachedImage {
                let newlySetPoster = poster == nil
                if newlySetPoster {
                    poster = cachedImage
                    if currentLOD == .poster {
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        if audibleRange != nil {
                            videoBackground.contents = cachedImage
                        } else {
                            layer.contents = cachedImage
                        }
                        CATransaction.commit()
                    }
                }
                store(cachedImage, for: keyMs, refreshAllTiles: newlySetPoster)
                return
            }
        }

        let generator = ensureStripGenerator()
        guard !Task.isCancelled else { return }
        let time = CMTime(value: keyMs, timescale: 1000)
        guard let (image, _) = try? await generator.image(at: time) else { return }
        guard !Task.isCancelled else { return }

        if isPoster {
            MediaCache.shared.savePoster(image, for: mediaURL, timeMs: posterCacheTimeMs)
        }

        let newlySetPoster = isPoster && poster == nil
        if newlySetPoster {
            poster = image
            if currentLOD == .poster {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                if audibleRange != nil {
                    videoBackground.contents = image
                } else {
                    layer.contents = image
                }
                CATransaction.commit()
            }
        }
        store(image, for: keyMs, refreshAllTiles: newlySetPoster)
    }

    /// Cancel in-flight filmstrip decoding without discarding assets (used for undoable deletes).
    func cancelFilmstrip() {
        FilmstripScheduler.shared.cancelAll(for: self)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        clearFilmstripTiles()
        CATransaction.commit()
        currentLOD = .offscreen
    }

    /// Tear down all UI layers and return AVFoundation handles so the caller can cancel and release them off the main thread.
    func prepareForTeardown() -> [AnyObject] {
        FilmstripScheduler.shared.cancelAll(for: self)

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
        transcriptionProgress = nil
        clearFilmstripTiles()
        currentLOD = .offscreen
        lastSyncedScale = -1
        waveformRenderKey = nil
        waveformRequestedURL = nil
        videoBackground.contents = nil
        layer.contents = nil
        layer.removeFromSuperlayer()
        return avHandles
    }

    private func store(_ thumb: CGImage, for key: Int64, refreshAllTiles: Bool = false) {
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
        guard currentLOD == .detailed, !tiles.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (idx, tile) in tiles.enumerated() where refreshAllTiles || tileKeys[idx] >= key {
            tile.contents = image(forKey: tileKeys[idx])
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
