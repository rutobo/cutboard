import AppKit
import AVFoundation
import UniformTypeIdentifiers

/// Infinite canvas in the style of Figma.
///
/// Coordinates: "world" (where clips live) and "screen" (view points, y pointing down).
///     screen = world * scale + offset
/// All content lives in `worldLayer`, and the camera is a single `sublayerTransform`,
/// so zoom/pan performance does not depend on the number of objects.
/// UI that should not scale (labels, selection frames, mini-player)
/// lives in `overlayLayer` in screen coordinates.
@MainActor
final class CanvasView: NSView {

    // MARK: Camera

    var scale: CGFloat = 1
    var offset: CGPoint = .zero
    let minScale: CGFloat = 0.02
    let maxScale: CGFloat = 64

    // MARK: Content

    var items: [CanvasItem] = []
    var selection: Set<UUID> = []
    var hoveredID: UUID?

    let worldLayer = CALayer()
    private let overlayLayer = CALayer()
    private let markerOverlayLayer = CALayer()
    var labels: [UUID: CATextLayer] = [:]
    private let selectionOutline = CAShapeLayer()
    private let aiHighlightOutline = CAShapeLayer()
    private let hoverOutline = CAShapeLayer()
    private let aiBadgeLayer = CALayer()
    private let aiBadgeDot = CALayer()
    private let aiBadgeText = CATextLayer()
    private var aiHighlightedIDs: Set<UUID> = []
    private var aiHighlightClearTask: Task<Void, Never>?
    private var aiBadgeHideTask: Task<Void, Never>?
    private var activeMCPTools: [String] = []
    private var lastAIStatusText: String?
    private let zoomBadge = CATextLayer()
    private let hintLayer = CATextLayer()
    private let dropHighlight = CALayer()
    /// Vertical line showing which clip edge we snapped to.
    private let snapGuide = CAShapeLayer()
    /// Snap radius to other clip edges, in screen points.
    private let clipSnapDistance: CGFloat = 10
    private var infoPopover: NSPopover?
    private var previewPanel: PreviewPanel?
    private var fullscreenWindow: FullscreenPreviewWindow?
    private var restorePreviewAfterFullscreen = false
    private var transcriptPanel: TranscriptPanel?
    var currentProjectURL: URL?

    /// Pinned yellow line (playhead): clip and time within it.
    var playhead: (itemID: UUID, time: Double)?
    private let playheadLine = CALayer()
    private let hoverLine = CALayer()
    /// Space was held to pan the canvas — releasing it will not toggle playback.
    private var spaceUsedForPan = false
    /// Currently playing clip chain and the composition build task.
    var playingChain: [CanvasItem] = []
    /// Left edge (world) of the playing composition — playback time starts here.
    private var playingOriginX: CGFloat = 0
    private var playbackTask: Task<Void, Never>?
    private var warmSequenceTask: Task<Void, Never>?
    var projectEpoch: UInt64 = 0
    private var activeUITranscriptionTasks: [UUID: Task<Void, Never>] = [:]

    // MARK: Viewport & topology cache

    private static let allCorners: CACornerMask = [
        .layerMinXMinYCorner, .layerMaxXMinYCorner,
        .layerMinXMaxYCorner, .layerMaxXMaxYCorner
    ]
    private var topologyDirty = true
    private var attachedCacheDirty = true
    private var cachedAttachedByTimeline: [UUID: [CanvasItem]] = [:]
    private var cachedCornerMasks: [UUID: CACornerMask] = [:]
    private var cachedHasClipBelow: Set<UUID> = []
    private var lastVisibleIDs: Set<UUID> = []
    private var attachedWorldLayerIDs: Set<UUID> = []
    private var filmstripDebounceTask: Task<Void, Never>?

    private final class UncheckedAVBox: @unchecked Sendable {
        let handles: [AnyObject]
        init(_ handles: [AnyObject]) { self.handles = handles }
    }

    func releaseAVHandlesOffMain(_ handles: [AnyObject]) {
        guard !handles.isEmpty else { return }
        let box = UncheckedAVBox(handles)
        DispatchQueue.global(qos: .utility).async {
            for obj in box.handles {
                if let gen = obj as? AVAssetImageGenerator {
                    gen.cancelAllCGImageGeneration()
                } else if let asset = obj as? AVAsset {
                    asset.cancelLoading()
                }
            }
            _ = box.handles
        }
    }
    struct SequenceClipKey: Equatable {
        let id: UUID
        let start: Double
        let order: CGFloat
        let sourceStart: Double
        let duration: Double
        let audioZero: Double?
        let audioStart: Double?
        let audioEnd: Double?
        let audioGainDB: Double
        let audioFadeIn: Double?
        let audioFadeOut: Double?
        let audioCrossfadeFrames: Int
        let fps: Double
    }
    struct CachedSequence {
        let key: [SequenceClipKey]
        let result: SequenceBuilder.Result
    }
    /// Cache of a single current composition so repeated Play/Pause and timeline scrubbing
    /// work instantaneously without rebuilding `AVMutableComposition`.
    var cachedSequence: CachedSequence?
    let miniPlayer = MiniPlayer()

    // MARK: Interaction

    private enum Drag {
        case none
        case pan(last: CGPoint)
        case move(startWorld: CGPoint, origins: [UUID: CGPoint], timelineBases: [UUID: (baseY: CGFloat, envTop: CGFloat, envBottom: CGFloat)])
        case resize(itemID: UUID, edge: Edge)
        /// Trimming from the left/right edge (as in classic NLEs).
        case trim(TrimState)
        /// Slipping a clip's source in/out window in Trim Edit Mode (W).
        case slip(SlipState)
        /// Selection marquee starting at `start` (screen); `base` is what was selected before (Shift).
        /// `limit` restricts selection to these clips (marquee inside an open group).
        case marquee(start: CGPoint, base: Set<UUID>, limit: Set<UUID>?)
        /// Dragging the pinned preview viewport.
        case miniPlayer(offset: CGSize)
        /// Dragging the playhead along the black timeline ruler.
        case scrubRuler(TimelineRuler)
    }

    /// A group of clips ("zone"): moves and selects as a single unit.
    struct CanvasGroup: Equatable {
        let id: UUID
        var name: String
        var members: Set<UUID>
        var colorIndex: Int
        var note: String?

        init(id: UUID = UUID(), name: String, members: Set<UUID>, colorIndex: Int = 0, note: String? = nil) {
            self.id = id
            self.name = name
            self.members = members
            self.colorIndex = colorIndex
            self.note = note
        }
    }
    var groups: [CanvasGroup] = []
    var groupCounter = 0

    // MARK: Undo state

    struct ItemState: Equatable {
        let id: UUID
        let frame: CGRect
        let sourceStart: Double
        let duration: Double
        /// Clip was still loading — do not restore duration/width; loading will set them.
        let ready: Bool
        /// Name of a Timeline block (empty for clips).
        let title: String
        /// Clip audio state (detached, replaced, or original).
        let audio: LinkedAudio?
        let audioGainDB: Double
        let audioFadeInSeconds: Double?
        let audioFadeOutSeconds: Double?
        /// Clip subtitles (timecodes in source-file seconds).
        let subtitles: [TranscriptSegment]
        /// Clip markers (timecodes in source-file seconds).
        let markers: [ClipMarker]
        /// Optional free-form note attached to the clip.
        let note: String?
        /// Base Y coordinate of a Timeline block (0 for clips).
        let timelineBaseY: CGFloat
        /// Track corridor bounds for a Timeline block (0 for clips).
        let trackEnvelopeTop: CGFloat
        let trackEnvelopeBottom: CGFloat
        /// Explicit semantic track layer for clips (nil for Timeline blocks).
        let trackLayer: Int?
    }
    struct Snapshot: Equatable {
        let items: [ItemState]
        let groups: [CanvasGroup]
        let groupCounter: Int
    }
    struct UndoTransaction {
        let id: UUID
        var name: String
        let initialSnapshot: Snapshot
        var opCount: Int = 0
        let timeoutSeconds: Double
        var timeoutTask: Task<Void, Never>?
    }
    var activeTransaction: UndoTransaction?
    var suppressUndoDepth: Int = 0
    /// Every clip ever created: a deleted clip is restored as the same object
    /// (preserving its layers and loaded frames).
    var registry: [UUID: CanvasItem] = [:]
    /// State before a drag began (move, resize height, trim).
    private var dragSnapshot: (snapshot: Snapshot, name: String)?
    /// Group currently open for editing (double-click). Only inside it can clips
    /// be selected individually, moved separately, resized vertically, and split.
    private var editingGroupID: UUID?
    private var groupHeaders: [UUID: GroupHeader] = [:]
    private let editingOutline = CAShapeLayer()
    private let marqueeLayer = CAShapeLayer()
    /// Vertical layout above a clip (screen points), top to bottom: ruler, group header, clip.
    private let rulerHeight: CGFloat = 18
    private let rulerGap: CGFloat = 3
    private let groupHeaderHeight: CGFloat = 20
    private let groupHeaderGap: CGFloat = 4
    /// Maximum height the timeline track ruler grows to when zooming out.
    /// Maximum height the timeline track ruler grows to when zooming out: 3 grid seconds vertically.
    private let timelineRulerMaxSeconds: CGFloat = 3
    /// Padding between a group frame and its clips, in screen points.
    private let groupPadding: CGFloat = 16
    private enum Edge {
        case top, bottom, left, right
        var isTrim: Bool { self == .left || self == .right }
    }
    /// Clip state when trimming starts and the bounds it can be dragged to.
    private struct TrimState {
        let itemID: UUID
        let edge: Edge
        let sourceStart: Double
        let duration: Double
        let minX: CGFloat
        /// End of the neighboring clip on the left / start of the neighbor on the right on the same track.
        let prevLimit: CGFloat
        let nextLimit: CGFloat
    }
    private struct SlipState {
        let itemID: UUID
        let startWorldX: CGFloat
        let initialSourceStart: Double
        let duration: Double
        let minX: CGFloat
    }
    private(set) var isTrimEditMode = false
    var onTrimEditModeChange: ((Bool) -> Void)?
    /// Clip edge under the cursor — can be dragged to adjust height.
    private var hoveredEdge: (id: UUID, edge: Edge)?
    /// How close to an edge (in screen points) resizing/trimming activates.
    private let edgeTolerance: CGFloat = 5
    private var drag: Drag = .none
    private var spaceHeld = false
    private var lastMouse: CGPoint?
    var didInitialCenter = false

    private let accent = NSColor(calibratedRed: 0.05, green: 0.6, blue: 1, alpha: 1)
    /// Single corner radius for all objects — clips, Timeline blocks, frames, badges.
    /// Defined in screen points so it stays constant while zooming (like in Figma).
    private let objectCornerRadius: CGFloat = 8
    private let background = NSColor(calibratedWhite: 0.118, alpha: 1)
    private let dotColor = NSColor(calibratedWhite: 1, alpha: 0.16)

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setupLayers()
        registerForDraggedTypes([.fileURL])
        addDefaultTimeline()

        NotificationCenter.default.addObserver(
            self, selector: #selector(windowKeyChanged),
            name: NSWindow.didResignKeyNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(frameRateChanged),
            name: .frameRateDidChange, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(clipNamesVisibilityChanged),
            name: .clipNamesVisibilityDidChange, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(subtitlesVisibilityChanged),
            name: .subtitlesVisibilityDidChange, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(audioSettingsChanged),
            name: .audioSettingsDidChange, object: nil)

        miniPlayer.onAttach = { [weak self] item in
            self?.previewPanel?.setAspect(item.aspect)
        }
        miniPlayer.onPlayingChanged = { [weak self] playing in
            self?.fullscreenWindow?.setPlaying(playing)
        }
        miniPlayer.onTime = { [weak self] time, duration in
            guard let self else { return }
            // During playback, time is composition time: find the topmost clip at this moment and its local time.
            if miniPlayer.isPlaying {
                if let (item, local) = locate(compositionTime: time) {
                    playhead = (item.id, local)
                    updatePlayheadLines()
                    refreshActiveSubtitle(item: item, localTime: local)
                } else {
                    clearActiveSubtitle()
                }
            } else {
                refreshActiveSubtitle()
            }
            let total = miniPlayer.displayTotal > 0 ? miniPlayer.displayTotal : duration
            if let panel = previewPanel, panel.isVisible {
                panel.show(name: miniPlayer.currentName, time: miniPlayer.displayOffset + time, duration: total,
                           text: miniPlayer.labelOverride)
            }
            if let fs = fullscreenWindow, fs.isVisible {
                fs.show(name: miniPlayer.currentName, time: miniPlayer.displayOffset + time, duration: total,
                        text: miniPlayer.labelOverride)
            }
        }
        miniPlayer.onPlaybackEnded = { [weak self] in
            guard let self, let last = playingChain.max(by: {
                ($0.frame.maxX, -$0.frame.minY) < ($1.frame.maxX, -$1.frame.minY)
            }), items.contains(where: { $0 === last }) else { return }
            playhead = (last.id, last.duration)
            playingChain = []
            needsDisplay = true
            updatePlayheadLines()
            updateHover()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func audioSettingsChanged() {
        cachedSequence = nil
    }

    private func setupLayers() {
        guard let root = layer else { return }

        worldLayer.anchorPoint = .zero
        overlayLayer.anchorPoint = .zero
        root.addSublayer(worldLayer)
        root.addSublayer(overlayLayer)

        for shape in [selectionOutline, hoverOutline] {
            shape.fillColor = nil
            shape.strokeColor = accent.cgColor
            shape.actions = ["path": NSNull(), "hidden": NSNull()]
        }
        selectionOutline.lineWidth = 1.5
        hoverOutline.lineWidth = 1.5
        hoverOutline.strokeColor = accent.withAlphaComponent(0.8).cgColor
        aiHighlightOutline.fillColor = nil
        aiHighlightOutline.strokeColor = NSColor(calibratedRed: 0.16, green: 0.84, blue: 0.78, alpha: 0.92).cgColor
        aiHighlightOutline.lineWidth = 2.5
        aiHighlightOutline.shadowColor = NSColor(calibratedRed: 0.16, green: 0.84, blue: 0.78, alpha: 0.85).cgColor
        aiHighlightOutline.shadowOpacity = 0.7
        aiHighlightOutline.shadowRadius = 6
        aiHighlightOutline.shadowOffset = .zero
        aiHighlightOutline.actions = ["path": NSNull(), "hidden": NSNull()]
        markerOverlayLayer.anchorPoint = .zero
        markerOverlayLayer.actions = ["sublayers": NSNull(), "position": NSNull(), "bounds": NSNull()]
        overlayLayer.addSublayer(markerOverlayLayer)
        overlayLayer.addSublayer(hoverOutline)
        overlayLayer.addSublayer(aiHighlightOutline)
        overlayLayer.addSublayer(selectionOutline)
        snapGuide.strokeColor = NSColor.systemPink.cgColor
        snapGuide.lineWidth = 1
        snapGuide.isHidden = true
        snapGuide.actions = ["path": NSNull(), "hidden": NSNull()]
        overlayLayer.addSublayer(snapGuide)

        // Dashed outline around clips of the group open for editing (neutral, not blue).
        editingOutline.fillColor = nil
        editingOutline.strokeColor = NSColor(white: 1, alpha: 0.3).cgColor
        editingOutline.lineWidth = 1
        editingOutline.lineDashPattern = [4, 3]
        marqueeLayer.fillColor = accent.withAlphaComponent(0.08).cgColor
        marqueeLayer.strokeColor = accent.cgColor
        marqueeLayer.lineWidth = 1
        marqueeLayer.isHidden = true
        for l in [editingOutline, marqueeLayer] {
            l.actions = ["path": NSNull(), "hidden": NSNull()]
        }
        overlayLayer.insertSublayer(editingOutline, at: 0)
        overlayLayer.addSublayer(marqueeLayer)
        hoverLine.backgroundColor = NSColor.systemYellow.withAlphaComponent(0.7).cgColor
        playheadLine.backgroundColor = NSColor.systemYellow.cgColor
        for l in [hoverLine, playheadLine] {
            l.isHidden = true
            l.actions = ["position": NSNull(), "bounds": NSNull(), "hidden": NSNull()]
            overlayLayer.addSublayer(l)
        }

        zoomBadge.fontSize = 11
        zoomBadge.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        zoomBadge.foregroundColor = NSColor(white: 0.85, alpha: 1).cgColor
        zoomBadge.backgroundColor = NSColor(white: 0.2, alpha: 0.9).cgColor
        zoomBadge.cornerRadius = 5
        zoomBadge.alignmentMode = .center
        overlayLayer.addSublayer(zoomBadge)

        hintLayer.string = "Drop video or audio here, or paste with ⌘V"
        hintLayer.fontSize = 15
        hintLayer.font = NSFont.systemFont(ofSize: 15, weight: .regular)
        hintLayer.foregroundColor = NSColor(white: 1, alpha: 0.35).cgColor
        hintLayer.alignmentMode = .center
        overlayLayer.addSublayer(hintLayer)

        dropHighlight.borderColor = accent.cgColor
        dropHighlight.borderWidth = 2
        dropHighlight.backgroundColor = accent.withAlphaComponent(0.06).cgColor
        dropHighlight.isHidden = true
        overlayLayer.addSublayer(dropHighlight)

        overlayLayer.addSublayer(miniPlayer.layer) // always on top

        aiBadgeLayer.backgroundColor = NSColor(calibratedRed: 0.08, green: 0.11, blue: 0.14, alpha: 0.88).cgColor
        aiBadgeLayer.cornerRadius = 12
        aiBadgeLayer.borderWidth = 1
        aiBadgeLayer.borderColor = NSColor(calibratedRed: 0.16, green: 0.84, blue: 0.78, alpha: 0.55).cgColor
        aiBadgeLayer.isHidden = true

        aiBadgeDot.cornerRadius = 4
        aiBadgeDot.backgroundColor = NSColor(calibratedRed: 0.16, green: 0.84, blue: 0.78, alpha: 1).cgColor
        aiBadgeLayer.addSublayer(aiBadgeDot)

        aiBadgeText.fontSize = 11.5
        aiBadgeText.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        aiBadgeText.foregroundColor = NSColor.white.cgColor
        aiBadgeText.alignmentMode = .left
        aiBadgeLayer.addSublayer(aiBadgeText)

        for l in [aiBadgeLayer, aiBadgeDot, aiBadgeText] as [CALayer] {
            l.actions = ["position": NSNull(), "bounds": NSNull(), "hidden": NSNull(),
                         "contents": NSNull(), "backgroundColor": NSNull(), "borderColor": NSNull()]
        }
        overlayLayer.addSublayer(aiBadgeLayer)

        for l in [worldLayer, overlayLayer, zoomBadge, hintLayer, dropHighlight] {
            l.actions = ["position": NSNull(), "bounds": NSNull(), "sublayerTransform": NSNull(),
                         "sublayers": NSNull(), "hidden": NSNull(), "contents": NSNull()]
        }
    }

    // MARK: - Layout & drawing

    override func layout() {
        super.layout()
        if !didInitialCenter, bounds.width > 0 {
            offset = CGPoint(x: bounds.midX, y: bounds.midY)
            didInitialCenter = true
        }
        noAnimation {
            worldLayer.frame = bounds
            overlayLayer.frame = bounds
            dropHighlight.frame = bounds.insetBy(dx: 1, dy: 1)
        }
        miniPlayer.ensureVisible(bounds: bounds)
        applyCamera()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let s = window?.backingScaleFactor ?? 2
        for l in [zoomBadge, hintLayer] { l.contentsScale = s }
        for l in labels.values { l.contentsScale = s }
        selectionOutline.contentsScale = s
        hoverOutline.contentsScale = s
        miniPlayer.setContentsScale(s)
        noAnimation { refreshOverlay(cameraOnly: true, scaleChanged: false) }
    }

    /// Dot grid acts as a time scale: adjacent dots are spaced exactly one second apart
    /// (`Timeline.secondWidth` world units) and anchored to world space, not screen space.
    /// When zoomed far out, dots fade smoothly so they do not merge into a solid fill.
    override func draw(_ dirtyRect: NSRect) {
        background.setFill()
        dirtyRect.fill()

        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        drawDots(in: ctx, dirtyRect: dirtyRect)
        drawTimelineBackdrops(in: ctx, dirtyRect: dirtyRect)
        // Rulers still draw even when dots are hidden: the timeline ruler is needed when zoomed far out.
        drawRulers(in: ctx, dirtyRect: dirtyRect)
    }

    private func drawDots(in ctx: CGContext, dirtyRect: NSRect) {
        let step = Timeline.secondWidth * scale
        let minVisibleStep: CGFloat = 4
        guard step >= minVisibleStep else { return }
        let fade = min(1, (step - minVisibleStep) / 8)
        let startX = offset.x.truncatingRemainder(dividingBy: step) - step
        let startY = offset.y.truncatingRemainder(dividingBy: step) - step
        let d: CGFloat = 1.5
        var rects: [CGRect] = []
        rects.reserveCapacity(Int((bounds.width / step + 2) * (bounds.height / step + 2)))
        var y = startY
        while y < bounds.maxY {
            if y + d >= dirtyRect.minY && y <= dirtyRect.maxY {
                var x = startX
                while x < bounds.maxX {
                    rects.append(CGRect(x: x - d / 2, y: y - d / 2, width: d, height: d))
                    x += step
                }
            }
            y += step
        }
        ctx.setFillColor(dotColor.withAlphaComponent(dotColor.alphaComponent * fade).cgColor)
        ctx.fill(rects)
    }

    // MARK: - Time ruler under clips

    /// Clips whose ruler is currently shown: hovered, playing,
    /// and being moved/trimmed. The whole chain gets a ruler if any clip in it qualifies.
    private func rulerActiveIDs() -> Set<UUID> {
        var ids = Set(playingChain.map(\.id))
        if let id = hoveredID { ids.insert(id) }
        switch drag {
        case .move(_, let origins, _): ids.formUnion(origins.keys)
        case .resize(let id, _): ids.insert(id)
        case .trim(let st): ids.insert(st.itemID)
        case .slip(let st): ids.insert(st.itemID)
        default: break
        }
        return ids
    }

    /// Mini time ruler under/above a clip — shown only on hover and during playback.
    /// Drawn in screen coordinates
    /// (crisp lines and text at any zoom) and only for the visible portion of the clip.
    /// Seconds are labeled at the finest step that fits without overlapping;
    /// when zoomed in enough, project frame ticks appear.
    /// The ruler of a track attached to a Timeline block is always visible, with time 0 at the block's right edge.
    private struct TimelineRuler {
        let clips: [CanvasItem]
        let rect: CGRect      // screen coordinates
        let duration: Double
        /// How many times taller than normal the ruler is (grows when zooming out).
        let k: CGFloat
    }

    /// Timeline ruler height: normal at 100% and closer, grows up to the cap when zooming out.
    private var timelineRulerHeight: CGFloat {
        min(max(rulerHeight, rulerHeight / scale), timelineRulerMaxSeconds * Timeline.secondWidth * scale)
    }

    // MARK: - Topology cache

    private func invalidateTopologyCache() {
        topologyDirty = true
        attachedCacheDirty = true
    }

    private func ensureAttachedCache() {
        guard attachedCacheDirty else { return }
        attachedCacheDirty = false
        var attached: [UUID: [CanvasItem]] = [:]
        for block in items where block.isTimeline {
            attached[block.id] = attachedClips(to: block)
        }
        cachedAttachedByTimeline = attached
    }

    private func ensureTopologyCache() {
        guard topologyDirty else { return }
        ensureAttachedCache()
        topologyDirty = false

        // O(N) vertical-stack lookup via rounded-Y bucketing.
        var byMinY: [Int: [CanvasItem]] = [:]
        byMinY.reserveCapacity(items.count)
        for item in items {
            let bucket = Int(item.frame.minY.rounded())
            byMinY[bucket, default: []].append(item)
        }

        var hasBelow = Set<UUID>()
        for item in items {
            let f = item.frame
            let targetBucket = Int(f.maxY.rounded())
            var found = false
            for bucket in (targetBucket - 1)...(targetBucket + 1) {
                guard let candidates = byMinY[bucket] else { continue }
                for other in candidates {
                    if other !== item
                        && abs(other.frame.minY - f.maxY) < 0.5
                        && f.minX < other.frame.maxX - 0.01
                        && other.frame.minX < f.maxX - 0.01 {
                        found = true
                        break
                    }
                }
                if found { break }
            }
            if found {
                hasBelow.insert(item.id)
            }
        }
        cachedHasClipBelow = hasBelow

        // O(N * T) corner masks (compare clips only against timeline blocks).
        let timelineBlocks = items.filter(\.isTimeline)
        let tol: CGFloat = 0.5
        var masks: [UUID: CACornerMask] = [:]
        if !timelineBlocks.isEmpty {
            var blocksMeetingClip = Set<UUID>()
            for item in items where !item.isTimeline && item.state == .ready && item.duration > 0 {
                var meetsTimelineOnLeft = false
                for b in timelineBlocks {
                    let bRect = b.visualFrame
                    if abs(item.frame.minX - b.frame.maxX) <= tol
                        && item.frame.minY < bRect.maxY - tol
                        && item.frame.maxY > bRect.minY + tol {
                        meetsTimelineOnLeft = true
                        blocksMeetingClip.insert(b.id)
                    }
                }
                if meetsTimelineOnLeft {
                    masks[item.id] = [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
                }
            }
            for b in timelineBlocks where blocksMeetingClip.contains(b.id)
                || (cachedAttachedByTimeline[b.id] ?? []).contains(where: { $0.frame.maxX > b.frame.maxX + 0.01 }) {
                masks[b.id] = [.layerMinXMinYCorner, .layerMinXMaxYCorner]
            }
        }
        cachedCornerMasks = masks
    }

    private func updateTimelineVisualExtensions() {
        ensureAttachedCache()
        let rulerBand = (timelineRulerHeight + 2) / max(scale, 0.0001)
        for block in items where block.isTimeline {
            let x0 = block.frame.maxX
            let clips = (cachedAttachedByTimeline[block.id] ?? []).filter { $0.frame.maxX > x0 + 0.01 }
            if let clipsTop = clips.map(\.frame.minY).min() {
                block.visualTopExtension = max(0, block.frame.minY - (clipsTop - rulerBand))
            } else {
                block.visualTopExtension = 0
            }
        }
    }

    /// Dark-gray track backdrop drawn behind clips attached to each `Timeline` block.
    private func drawTimelineBackdrops(in ctx: CGContext, dirtyRect: NSRect) {
        ensureAttachedCache()
        let h = timelineRulerHeight
        for block in items where block.isTimeline {
            let x0 = block.frame.maxX
            let clips = (cachedAttachedByTimeline[block.id] ?? []).filter { $0.frame.maxX > x0 + 0.01 }
            guard let endX = clips.map(\.frame.maxX).max(),
                  let clipsTop = clips.map(\.frame.minY).min(),
                  let clipsBottom = clips.map(\.frame.maxY).max() else { continue }
            let left = x0 * scale + offset.x
            let right = endX * scale + offset.x
            let rulerBottom = clipsTop * scale + offset.y - 2
            let rulerTop = rulerBottom - h
            let trackBottom = max(block.frame.maxY, clipsBottom) * scale + offset.y
            let fullRect = CGRect(x: left, y: rulerTop, width: right - left, height: trackBottom - rulerTop)
            guard fullRect.width > 0, fullRect.height > 0,
                  fullRect.intersects(dirtyRect), fullRect.intersects(bounds) else { continue }

            let drawLeft = max(fullRect.minX, dirtyRect.minX - objectCornerRadius - 4)
            let drawRight = min(fullRect.maxX, dirtyRect.maxX + objectCornerRadius + 4)
            guard drawRight > drawLeft else { continue }
            let visibleRect = CGRect(x: drawLeft, y: fullRect.minY, width: drawRight - drawLeft, height: fullRect.height)
            let roundRight = drawRight >= fullRect.maxX - 0.5
            let mask: CACornerMask = roundRight ? [.layerMaxXMinYCorner, .layerMaxXMaxYCorner] : []
            let cr = min(objectCornerRadius, visibleRect.height / 2, visibleRect.width / 2)

            ctx.setFillColor(NSColor(calibratedWhite: 0.085, alpha: 1).cgColor)
            ctx.addPath(roundedRectPath(visibleRect, radius: cr, mask: mask))
            ctx.fillPath()

            // Stroke right, top, and bottom so the left edge sits flush under the Timeline block.
            let strokeRect = CGRect(
                x: visibleRect.minX,
                y: visibleRect.minY + 0.5,
                width: max(0, visibleRect.width - (roundRight ? 0.5 : 0)),
                height: max(0, visibleRect.height - 1)
            )
            ctx.setStrokeColor(NSColor(white: 1, alpha: 0.08).cgColor)
            ctx.setLineWidth(1)
            ctx.addPath(roundedRectPath(strokeRect, radius: max(0, cr - 0.5), mask: mask))
            ctx.strokePath()
        }
    }

    /// Timeline track ruler sits above the topmost clip of the track, and the block top extends
    /// flush with its top (see `syncTimelineBlocks`).
    private func timelineRulers() -> [TimelineRuler] {
        ensureAttachedCache()
        let h = timelineRulerHeight
        var result: [TimelineRuler] = []
        for block in items where block.isTimeline {
            let x0 = block.frame.maxX
            let clips = (cachedAttachedByTimeline[block.id] ?? []).filter { $0.frame.maxX > x0 + 0.01 }
            guard let endX = clips.map(\.frame.maxX).max(), let clipsTop = clips.map(\.frame.minY).min() else { continue }
            let bottom = clipsTop * scale + offset.y - 2
            let left = x0 * scale + offset.x, right = endX * scale + offset.x
            result.append(TimelineRuler(clips: clips, rect: CGRect(x: left, y: bottom - h, width: right - left, height: h),
                                        duration: Double((endX - x0) / Timeline.secondWidth), k: h / rulerHeight))
        }
        return result
    }

    /// Fit Timeline blocks to their attached tracks: frame spans from the top of the highest clip
    /// to the bottom of the lowest, and visually extends upward by the ruler height (in screen points)
    /// so its top is always flush with the ruler. An empty block returns to its default height.
    func syncTimelineBlocks() {
        ensureAttachedCache()
        let rulerBand = (timelineRulerHeight + 2) / max(scale, 0.0001)
        for block in items where block.isTimeline {
            let clips = (cachedAttachedByTimeline[block.id] ?? []).filter { $0.frame.maxX > block.frame.maxX + 0.01 }
            guard let clipsTop = clips.map(\.frame.minY).min(),
                  let clipsBottom = clips.map(\.frame.maxY).max() else {
                block.applyTimelineEmpty()
                continue
            }
            let top = min(block.timelineBaseY, clipsTop)
            let bottom = max(block.timelineBaseY + Timeline.defaultClipHeight, clipsBottom)
            block.applyTimelineAutoFit(top: top, bottom: bottom)
            // Tighten the corridor to the current clips so dragging a clip far away shrinks it immediately.
            block.trackEnvelopeTop = min(block.timelineBaseY, clipsTop)
            block.trackEnvelopeBottom = max(block.timelineBaseY + Timeline.defaultClipHeight * 1.5, clipsBottom)
            block.visualTopExtension = max(0, block.frame.minY - (clipsTop - rulerBand))
        }
    }

    /// Working portion of the block that clips snap to (excluding the visual extension for the ruler).
    private func timelineContentRect(_ block: CanvasItem) -> CGRect { block.frame }

    /// Mini time rulers above clips. Drawn in screen coordinates (crisp at any zoom),
    /// only for the visible portion. Which rulers are visible:
    /// - tracks attached to a Timeline block: always (taller when zoomed out);
    /// - shared ruler of a group open for editing: throughout editing;
    /// - abutting clip chains: on hover, playback, or dragging.
    private func drawRulers(in ctx: CGContext, dirtyRect: NSRect) {
        let secondPx = Timeline.secondWidth * scale
        let rate = ProjectSettings.shared.frameRate
        let framePx = secondPx / CGFloat(rate.fps)

        struct Spec { let ruler: CGRect; let originX: CGFloat; let duration: Double; let k: CGFloat; var flatLeft: Bool = false }
        var specs: [Spec] = []

        let timeline = timelineRulers()
        let attachedIDs = Set(timeline.flatMap { $0.clips.map(\.id) })
        for tl in timeline {
            specs.append(Spec(ruler: tl.rect, originX: tl.rect.minX, duration: tl.duration, k: tl.k, flatLeft: true))
        }

        // Regular clip rulers only appear while one second is at least 8 screen points wide.
        if secondPx >= 8 {
            let editingGroup = groups.first { $0.id == editingGroupID }
            if let g = editingGroup, g.members.isDisjoint(with: attachedIDs), let header = groupHeaderRect(g) {
                let frames = items.filter { g.members.contains($0.id) }.map(\.frame)
                if let first = frames.first {
                    let union = frames.dropFirst().reduce(first) { $0.union($1) }
                    let r = toScreen(union)
                    specs.append(Spec(
                        ruler: CGRect(x: r.minX, y: header.minY - rulerGap - rulerHeight, width: r.width, height: rulerHeight),
                        originX: r.minX, duration: Double(union.width / Timeline.secondWidth), k: 1))
                }
            }

            let active = rulerActiveIDs()
            let nonTimelineActive = active.subtracting(attachedIDs)
            if !nonTimelineActive.isEmpty {
                for chain in clipChains(containing: nonTimelineActive) {
                    // Timeline tracks have their own permanent ruler; an open group has a shared one.
                    if chain.contains(where: { attachedIDs.contains($0.id) }) { continue }
                    if let g = editingGroup, chain.contains(where: { g.members.contains($0.id) }) { continue }
                    let union = chain.dropFirst().reduce(chain[0].frame) { $0.union($1.frame) }
                    let r = toScreen(union)
                    // Ruler sits above the clip, or above the group header if the clip is in a group.
                    let topY = chain.map { clip -> CGFloat in
                        if let g = groupOf(clip.id), let h = groupHeaderRect(g) { return h.minY }
                        return toScreen(clip.frame).minY
                    }.min() ?? r.minY
                    specs.append(Spec(
                        ruler: CGRect(x: r.minX, y: topY - rulerGap - rulerHeight, width: r.width, height: rulerHeight),
                        originX: r.minX, duration: chain.reduce(0) { $0 + $1.duration }, k: 1))
                }
            }
        }

        let base = CGMutablePath(), seconds = CGMutablePath(), frames = CGMutablePath()
        let labelSteps: [Double] = [1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 1800, 3600]

        for spec in specs {
            let ruler = spec.ruler, duration = spec.duration, k = spec.k
            guard ruler.intersects(dirtyRect), ruler.intersects(bounds) else { continue }

            // Dark backdrop behind the ruler.
            ctx.setFillColor(NSColor(white: 0.06, alpha: 0.96).cgColor)
            ctx.setStrokeColor(NSColor(white: 1, alpha: 0.12).cgColor)
            ctx.setLineWidth(1)
            let cr = min(objectCornerRadius, ruler.height / 2)
            let rulerMask: CACornerMask = spec.flatLeft
                ? [.layerMaxXMinYCorner]
                : [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
            ctx.addPath(roundedRectPath(ruler.insetBy(dx: 0.5, dy: 0.5), radius: cr, mask: rulerMask))
            ctx.drawPath(using: .fillStroke)

            // Labels and ticks scale up with the ruler height.
            let font = NSFont.monospacedDigitSystemFont(ofSize: 9 * k, weight: .regular)
            let majorAttrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor(white: 1, alpha: 0.55)]
            let frameAttrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor(white: 1, alpha: 0.3)]
            // Second label step: the first interval where labels do not overlap.
            let labelStep = labelSteps.first { CGFloat($0) * secondPx >= 46 * k } ?? 3600
            let labelY = ruler.minY + 3 * k

            let visMinX = max(ruler.minX, dirtyRect.minX - 40)
            let visMaxX = min(ruler.maxX, dirtyRect.maxX + 40)
            guard visMaxX > visMinX else { continue }
            let t0 = max(0, Double((visMinX - spec.originX) / secondPx))
            let t1 = min(duration, Double((visMaxX - spec.originX) / secondPx))
            let x = { (t: Double) -> CGFloat in (spec.originX + CGFloat(t) * secondPx).rounded() + 0.5 }

            // Baseline hugs the clip below; ticks grow upward.
            base.move(to: CGPoint(x: visMinX, y: ruler.maxY - 0.5))
            base.addLine(to: CGPoint(x: visMaxX, y: ruler.maxY - 0.5))

            // Frames
            if framePx >= 5 {
                let f0 = Int((t0 * rate.fps).rounded(.down)), f1 = Int((t1 * rate.fps).rounded(.up))
                for f in max(f0, 0)...max(f1, 0) where f % rate.nominal != 0 {
                    let t = Double(f) / rate.fps
                    guard t <= duration else { break }
                    frames.move(to: CGPoint(x: x(t), y: ruler.maxY))
                    frames.addLine(to: CGPoint(x: x(t), y: ruler.maxY - 3 * k))
                    if framePx >= 34 * k {
                        (String(f % rate.nominal) as NSString).draw(at: CGPoint(x: x(t) + 2, y: labelY), withAttributes: frameAttrs)
                    }
                }
            }

            // Seconds: when zoomed far out, draw only labeled ticks at the label step.
            let step = secondPx >= 12 ? 1 : max(1, Int(labelStep))
            var sec = (Int(t0.rounded(.down)) / step) * step
            while Double(sec) <= t1 {
                let t = Double(sec)
                let isLabel = sec % Int(labelStep) == 0
                seconds.move(to: CGPoint(x: x(t), y: ruler.maxY))
                seconds.addLine(to: CGPoint(x: x(t), y: ruler.maxY - (isLabel ? 8 : 5) * k))
                if isLabel {
                    (formatTime(t) as NSString).draw(at: CGPoint(x: x(t) + 3 * k, y: labelY), withAttributes: majorAttrs)
                }
                sec += step
            }
        }

        ctx.setLineWidth(1)
        ctx.setStrokeColor(NSColor(white: 1, alpha: 0.18).cgColor)
        ctx.addPath(base); ctx.strokePath()
        ctx.setStrokeColor(NSColor(white: 1, alpha: 0.22).cgColor)
        ctx.addPath(frames); ctx.strokePath()
        ctx.setStrokeColor(NSColor(white: 1, alpha: 0.5).cgColor)
        ctx.addPath(seconds); ctx.strokePath()
    }

    // MARK: - Camera

    func applyCamera(scaleChanged: Bool = true, interactiveMotion: Bool = false) {
        noAnimation {
            var t = CATransform3DMakeTranslation(offset.x, offset.y, 0)
            t = CATransform3DScale(t, scale, scale, 1)
            worldLayer.sublayerTransform = t
            refreshOverlay(cameraOnly: true, scaleChanged: scaleChanged)
        }
        needsDisplay = true
        scheduleFilmstripUpdate(debounced: interactiveMotion)
        if !interactiveMotion {
            updateHover()
        }
    }

    private func visibleWorldRect(marginFactor: CGFloat = 0.25) -> CGRect {
        let marginX = bounds.width * marginFactor
        let marginY = bounds.height * marginFactor
        let a = toWorld(CGPoint(x: bounds.minX - marginX, y: bounds.minY - marginY))
        let b = toWorld(CGPoint(x: bounds.maxX + marginX, y: bounds.maxY + marginY))
        return CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y)
    }

    private func scheduleFilmstripUpdate(debounced: Bool) {
        filmstripDebounceTask?.cancel()
        filmstripDebounceTask = nil
        if debounced {
            filmstripDebounceTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(85))
                guard !Task.isCancelled, let self else { return }
                self.filmstripDebounceTask = nil
                self.updateFilmstrips()
                self.updateHover()
            }
        } else {
            updateFilmstrips()
        }
    }

    /// Sync viewport LOD / filmstrip tiles for visible clips (with edge padding)
    /// and schedule missing frames via the global bounded `FilmstripScheduler`.
    func updateFilmstrips() {
        filmstripDebounceTask?.cancel()
        filmstripDebounceTask = nil

        ensureTopologyCache()
        let visibleWorld = visibleWorldRect(marginFactor: 0.25)
        let safeScale = max(scale, 0.0001)

        var requests: [FilmstripScheduler.Request] = []
        var visibleIDs = Set<UUID>()
        visibleIDs.reserveCapacity(min(items.count, 128))

        noAnimation {
            for item in items {
                let vis = item.visualFrame.intersects(visibleWorld)
                if !vis {
                    if lastVisibleIDs.contains(item.id) || item.currentLOD != .offscreen {
                        let mask = cornerMask(for: item)
                        _ = item.syncViewport(
                            visibleWorld: visibleWorld,
                            scale: safeScale,
                            cornerRadius: 0,
                            maskedCorners: mask,
                            collectRequests: false
                        )
                    }
                    continue
                }
                visibleIDs.insert(item.id)
                let r = toScreen(item.visualFrame)
                let cornerRadius = min(objectCornerRadius, r.width / 2, r.height / 2) / safeScale
                let mask = cornerMask(for: item)
                let itemRequests = item.syncViewport(
                    visibleWorld: visibleWorld,
                    scale: safeScale,
                    cornerRadius: cornerRadius,
                    maskedCorners: mask,
                    collectRequests: true
                )
                if !itemRequests.isEmpty {
                    requests.append(contentsOf: itemRequests)
                }
            }
        }

        lastVisibleIDs = visibleIDs
        FilmstripScheduler.shared.replaceQueue(with: requests)
    }

    private func toScreen(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX * scale + offset.x, y: r.minY * scale + offset.y,
               width: r.width * scale, height: r.height * scale)
    }

    func toWorld(_ p: CGPoint) -> CGPoint {
        CGPoint(x: (p.x - offset.x) / scale, y: (p.y - offset.y) / scale)
    }

    var viewCenter: CGPoint { CGPoint(x: bounds.midX, y: bounds.midY) }

    /// Zoom while keeping the world point under `anchor` (cursor or screen center) fixed.
    private func zoom(to newScale: CGFloat, around anchor: CGPoint, interactiveMotion: Bool = false) {
        stopCameraAnimation()
        let clamped = min(max(newScale, minScale), maxScale)
        let w = toWorld(anchor)
        scale = clamped
        offset = CGPoint(x: anchor.x - w.x * scale, y: anchor.y - w.y * scale)
        applyCamera(scaleChanged: true, interactiveMotion: interactiveMotion)
    }

    private func zoomStep(_ factor: CGFloat) {
        zoom(to: scale * factor, around: viewCenter)
    }

    @objc func zoomIn(_ sender: Any?) { zoomStep(2) }
    @objc func zoomOut(_ sender: Any?) { zoomStep(0.5) }
    @objc func zoomToActualSize(_ sender: Any?) { zoom(to: 1, around: viewCenter) }

    @objc func zoomToFit(_ sender: Any?) {
        guard let first = items.first else {
            scale = 1
            offset = viewCenter
            applyCamera()
            return
        }
        let union = items.dropFirst().reduce(first.frame) { $0.union($1.frame) }
        let pad: CGFloat = 80
        let avail = CGSize(width: max(bounds.width - pad * 2, 50), height: max(bounds.height - pad * 2, 50))
        scale = min(max(min(avail.width / union.width, avail.height / union.height), minScale), 8)
        offset = CGPoint(x: bounds.midX - union.midX * scale, y: bounds.midY - union.midY * scale)
        applyCamera()
    }

    // MARK: - Overlay

    func updateOverlay() {
        invalidateTopologyCache()
        refreshOverlay(cameraOnly: false, scaleChanged: true)
    }

    private func refreshOverlay(cameraOnly: Bool, scaleChanged: Bool) {
        let visibleWorld = visibleWorldRect(marginFactor: 0.25)
        let layerVisibleWorld = visibleWorldRect(marginFactor: 0.35)

        if !cameraOnly || topologyDirty {
            syncTimelineBlocks()
            ensureTopologyCache()
        } else if scaleChanged {
            updateTimelineVisualExtensions()
        }

        needsDisplay = true // clip rulers are drawn together with the grid
        let s = window?.backingScaleFactor ?? 2
        let safeScale = max(scale, 0.0001)
        let hideClipNames = ProjectSettings.shared.hideClipNames
        let labelFont = NSFont.systemFont(ofSize: 11, weight: .medium)
        let labelAttrs: [NSAttributedString.Key: Any] = [.font: labelFont]

        var visibleIDs = Set<UUID>()
        visibleIDs.reserveCapacity(min(items.count, 128))
        var nextAttachedIDs = Set<UUID>()
        nextAttachedIDs.reserveCapacity(min(items.count, 160))

        noAnimation {
            for (index, item) in items.enumerated() {
                let z = CGFloat(index)
                if item.visualFrame.intersects(layerVisibleWorld) {
                    if item.layer.superlayer !== worldLayer {
                        worldLayer.addSublayer(item.layer)
                        item.layer.zPosition = z
                    } else if !cameraOnly, item.layer.zPosition != z {
                        item.layer.zPosition = z
                    }
                    nextAttachedIDs.insert(item.id)
                } else if item.layer.superlayer === worldLayer {
                    item.layer.removeFromSuperlayer()
                }

                let vis = item.visualFrame.intersects(visibleWorld)
                if !vis {
                    if lastVisibleIDs.contains(item.id) || item.currentLOD != .offscreen {
                        let mask = cornerMask(for: item)
                        _ = item.syncViewport(
                            visibleWorld: visibleWorld,
                            scale: safeScale,
                            cornerRadius: 0,
                            maskedCorners: mask,
                            collectRequests: false
                        )
                    }
                    if let existingLabel = labels[item.id], !existingLabel.isHidden {
                        existingLabel.isHidden = true
                    }
                    continue
                }

                visibleIDs.insert(item.id)
                let r = toScreen(item.visualFrame)
                // Clip layer lives in world space and scales with zoom — divide radius by scale
                // so it always looks the same on screen.
                let cornerRadius = min(objectCornerRadius, r.width / 2, r.height / 2) / safeScale
                let mask = cornerMask(for: item)
                _ = item.syncViewport(
                    visibleWorld: visibleWorld,
                    scale: safeScale,
                    cornerRadius: cornerRadius,
                    maskedCorners: mask,
                    collectRequests: false
                )

                if item.isTimeline {
                    // Timeline block: label centered on the black rectangle (never hidden by settings).
                    if r.width < 48 || item === renamingBlock {
                        if let existingLabel = labels[item.id], !existingLabel.isHidden {
                            existingLabel.isHidden = true
                        }
                        continue
                    }
                    let label = labels[item.id] ?? makeLabel(for: item, scale: s)
                    if (label.string as? String) != item.name {
                        label.string = item.name
                    }
                    label.fontSize = 13
                    label.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
                    label.foregroundColor = NSColor.white.cgColor
                    label.backgroundColor = nil
                    label.alignmentMode = .center
                    label.isHidden = false
                    label.frame = CGRect(x: r.minX, y: r.midY - 9, width: r.width, height: 18)
                    continue
                }

                if r.width < 48 || hideClipNames {
                    if let existingLabel = labels[item.id], !existingLabel.isHidden {
                        existingLabel.isHidden = true
                    }
                    continue
                }

                let label = labels[item.id] ?? makeLabel(for: item, scale: s)
                let suffix = item.state == .failed ? " · failed to open"
                    : item.duration > 0 ? " · \(formatTime(item.duration))" : ""
                let text = item.name + suffix
                if (label.string as? String) != text {
                    label.string = text
                }
                label.foregroundColor = (selection.contains(item.id) ? accent : NSColor(white: 0.62, alpha: 1)).cgColor
                label.isHidden = false
                if hasClipBelow(item) {
                    // Another clip is stacked directly below (layers) — place name on a dark pill over the clip.
                    let w = (text as NSString).size(withAttributes: labelAttrs).width + 12
                    label.backgroundColor = NSColor(white: 0, alpha: 0.6).cgColor
                    label.cornerRadius = 3
                    label.alignmentMode = .center
                    label.frame = CGRect(x: r.minX + 4, y: r.minY + 4, width: min(w, max(r.width - 8, 48)), height: 15)
                } else {
                    label.backgroundColor = nil
                    label.alignmentMode = .natural
                    label.frame = CGRect(x: r.minX, y: r.maxY + 4, width: max(r.width, 48), height: 15)
                }
            }

            let staleAttachedIDs = attachedWorldLayerIDs.subtracting(nextAttachedIDs)
            if !staleAttachedIDs.isEmpty {
                for staleID in staleAttachedIDs {
                    if let staleItem = registry[staleID], staleItem.layer.superlayer === worldLayer {
                        staleItem.layer.removeFromSuperlayer()
                    }
                }
            }
        }

        attachedWorldLayerIDs = nextAttachedIDs
        lastVisibleIDs = visibleIDs

        let pct = "\(Int((scale * 100).rounded()))%"
        if (zoomBadge.string as? String) != pct {
            zoomBadge.string = pct
        }
        let bw = CGFloat(pct.count) * 7 + 16
        zoomBadge.frame = CGRect(x: bounds.width - bw - 12, y: bounds.height - 22 - 12, width: bw, height: 22)

        updateGroupHeaders(scale: s)
        updateMarkersAndNotes(scale: s, visibleIDs: visibleIDs)

        hintLayer.isHidden = items.contains { !$0.isTimeline }
        hintLayer.frame = CGRect(x: 0, y: bounds.midY + 90, width: bounds.width, height: 22) // below Timeline block
        positionRenameField()

        updateOutlines()
        updateAIOverlay()
        if !cameraOnly {
            syncTranscriptPanelIfVisible()
        }
    }

    private func makeLabel(for item: CanvasItem, scale s: CGFloat) -> CATextLayer {
        let label = CATextLayer()
        label.fontSize = 11
        label.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        label.truncationMode = .end
        label.contentsScale = s
        label.actions = ["position": NSNull(), "bounds": NSNull(), "contents": NSNull(),
                         "hidden": NSNull(), "foregroundColor": NSNull()]
        overlayLayer.insertSublayer(label, below: markerOverlayLayer)
        labels[item.id] = label
        return label
    }

    private func updateMarkersAndNotes(scale s: CGFloat, visibleIDs: Set<UUID>) {
        var anyVisibleAnnotated = false
        for item in items where visibleIDs.contains(item.id) && !item.isTimeline && item.state == .ready {
            if !item.markers.isEmpty || !(item.note?.isEmpty ?? true) {
                anyVisibleAnnotated = true
                break
            }
        }
        guard anyVisibleAnnotated else {
            if !(markerOverlayLayer.sublayers?.isEmpty ?? true) {
                noAnimation { markerOverlayLayer.sublayers = nil }
            }
            return
        }

        noAnimation {
            markerOverlayLayer.sublayers = nil
            let pillFont = NSFont.systemFont(ofSize: 9.5, weight: .semibold)
            let noteFont = NSFont.systemFont(ofSize: 9.5, weight: .medium)
            let pillAttrs: [NSAttributedString.Key: Any] = [.font: pillFont]
            let noteAttrs: [NSAttributedString.Key: Any] = [.font: noteFont]

            for item in items where visibleIDs.contains(item.id) && !item.isTimeline && item.state == .ready {
                let hasNote = !(item.note?.isEmpty ?? true)
                if item.markers.isEmpty && !hasNote { continue }

                let r = toScreen(item.frame)
                if !r.intersects(bounds) || r.width < 12 { continue }

                let activeMarkers = item.markers
                    .filter { $0.time >= item.sourceStart - 0.005 && $0.time <= item.sourceStart + item.duration + 0.005 }
                    .sorted { $0.time < $1.time }

                var lastPillMaxX: CGFloat = -.greatestFiniteMagnitude
                for m in activeMarkers {
                    let localSec = max(0, min(item.duration, m.time - item.sourceStart))
                    let worldX = item.frame.minX + Timeline.width(forSeconds: localSec)
                    let sx = worldX * scale + offset.x
                    if sx < r.minX - 4 || sx > r.maxX + 4 { continue }

                    let style = Self.colorEntry(for: m.color)

                    let tick = CALayer()
                    tick.backgroundColor = style.color.cgColor
                    tick.frame = CGRect(x: sx - 1, y: r.minY, width: 2, height: min(r.height, 14))
                    markerOverlayLayer.addSublayer(tick)

                    let cap = CALayer()
                    cap.backgroundColor = style.color.cgColor
                    cap.cornerRadius = 3.5
                    cap.frame = CGRect(x: sx - 3.5, y: r.minY + 1, width: 7, height: 7)
                    markerOverlayLayer.addSublayer(cap)

                    if r.width >= 60 && !m.label.isEmpty {
                        let availW = r.maxX - sx - 6
                        if availW >= 18 {
                            let textW = (m.label as NSString).size(withAttributes: pillAttrs).width + 8
                            let pillW = min(min(110, availW), max(18, textW))
                            let pillX = sx + 4
                            if pillX >= lastPillMaxX + 3 {
                                let pill = CATextLayer()
                                pill.string = m.label
                                pill.font = pillFont
                                pill.fontSize = 9.5
                                pill.foregroundColor = style.text.cgColor
                                pill.backgroundColor = style.color.cgColor
                                pill.cornerRadius = 3
                                pill.truncationMode = .end
                                pill.alignmentMode = .center
                                pill.contentsScale = s
                                pill.frame = CGRect(x: pillX, y: r.minY + 2, width: pillW, height: 14)
                                markerOverlayLayer.addSublayer(pill)
                                lastPillMaxX = pillX + pillW
                            }
                        }
                    }
                }

                if let note = item.note, !note.isEmpty, r.width >= 36 {
                    let maxW = min(120, r.width - 10)
                    if maxW >= 18 {
                        let textW = (note as NSString).size(withAttributes: noteAttrs).width + 8
                        let bw = min(maxW, max(20, textW))
                        let badge = CATextLayer()
                        badge.string = note
                        badge.font = noteFont
                        badge.fontSize = 9.5
                        badge.foregroundColor = NSColor.white.cgColor
                        badge.backgroundColor = NSColor(white: 0, alpha: 0.68).cgColor
                        badge.cornerRadius = 3
                        badge.truncationMode = .end
                        badge.alignmentMode = .center
                        badge.contentsScale = s
                        badge.frame = CGRect(x: r.maxX - bw - 4, y: r.maxY - 17, width: bw, height: 14)
                        markerOverlayLayer.addSublayer(badge)
                    }
                }
            }
        }
    }

    /// Returns which corners should remain rounded for `item`.
    /// When a Timeline block's right edge meets a clip's left edge, both meeting edges become square.
    private func cornerMask(for item: CanvasItem) -> CACornerMask {
        ensureTopologyCache()
        return cachedCornerMasks[item.id] ?? Self.allCorners
    }

    /// Rounded rect path respecting per-corner mask in flipped (top-left origin) coordinates.
    private func roundedRectPath(_ r: CGRect, radius: CGFloat, mask: CACornerMask) -> CGPath {
        let maxR = max(0, min(radius, r.width / 2, r.height / 2))
        let tl: CGFloat = mask.contains(.layerMinXMinYCorner) ? maxR : 0
        let tr: CGFloat = mask.contains(.layerMaxXMinYCorner) ? maxR : 0
        let br: CGFloat = mask.contains(.layerMaxXMaxYCorner) ? maxR : 0
        let bl: CGFloat = mask.contains(.layerMinXMaxYCorner) ? maxR : 0

        let p = CGMutablePath()
        p.move(to: CGPoint(x: r.minX + tl, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX - tr, y: r.minY))
        if tr > 0 {
            p.addArc(tangent1End: CGPoint(x: r.maxX, y: r.minY),
                     tangent2End: CGPoint(x: r.maxX, y: r.minY + tr), radius: tr)
        }
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - br))
        if br > 0 {
            p.addArc(tangent1End: CGPoint(x: r.maxX, y: r.maxY),
                     tangent2End: CGPoint(x: r.maxX - br, y: r.maxY), radius: br)
        }
        p.addLine(to: CGPoint(x: r.minX + bl, y: r.maxY))
        if bl > 0 {
            p.addArc(tangent1End: CGPoint(x: r.minX, y: r.maxY),
                     tangent2End: CGPoint(x: r.minX, y: r.maxY - bl), radius: bl)
        }
        p.addLine(to: CGPoint(x: r.minX, y: r.minY + tl))
        if tl > 0 {
            p.addArc(tangent1End: CGPoint(x: r.minX, y: r.minY),
                     tangent2End: CGPoint(x: r.minX + tl, y: r.minY), radius: tl)
        }
        p.closeSubpath()
        return p
    }

    private func updateOutlines() {
        needsDisplay = true // clip ruler depends on which clip is hovered
        let visibleBounds = bounds.insetBy(dx: -40, dy: -40)

        let trimTargetID: UUID? = {
            guard isTrimEditMode else { return nil }
            if case .slip(let st) = drag { return st.itemID }
            if let id = hoveredID, let item = item(with: id), item.state == .ready, !isLocked(item) {
                return id
            }
            return nil
        }()

        noAnimation {
            let sel = CGMutablePath()
            if !selection.isEmpty {
                let inSelectedGroups: Set<UUID> = groups.isEmpty ? [] : groups
                    .filter { $0.id != editingGroupID && $0.members.isSubset(of: selection) }
                    .reduce(into: Set<UUID>()) { $0.formUnion($1.members) }
                for item in items where selection.contains(item.id) && !inSelectedGroups.contains(item.id) && item.id != trimTargetID {
                    let r = toScreen(item.visualFrame).insetBy(dx: -0.75, dy: -0.75)
                    guard r.intersects(visibleBounds) else { continue }
                    let cr = min(objectCornerRadius + 0.75, r.width / 2, r.height / 2)
                    sel.addPath(roundedRectPath(r, radius: cr, mask: cornerMask(for: item)))
                }
            }
            selectionOutline.path = sel

            let aiPath = CGMutablePath()
            if !aiHighlightedIDs.isEmpty {
                for item in items where aiHighlightedIDs.contains(item.id) {
                    let r = toScreen(item.visualFrame).insetBy(dx: -1.5, dy: -1.5)
                    guard r.intersects(visibleBounds) else { continue }
                    let cr = min(objectCornerRadius + 1.5, r.width / 2, r.height / 2)
                    aiPath.addPath(roundedRectPath(r, radius: cr, mask: cornerMask(for: item)))
                }
            }
            aiHighlightOutline.path = aiPath

            if let id = trimTargetID, let item = item(with: id) {
                hoverOutline.strokeColor = NSColor(calibratedRed: 1.0, green: 0.25, blue: 0.20, alpha: 0.95).cgColor
                hoverOutline.lineWidth = 2.0
                let r = toScreen(item.visualFrame).insetBy(dx: -1.0, dy: -1.0)
                if r.intersects(visibleBounds) {
                    let cr = min(objectCornerRadius + 1.0, r.width / 2, r.height / 2)
                    hoverOutline.path = roundedRectPath(r, radius: cr, mask: cornerMask(for: item))
                    hoverOutline.isHidden = false
                } else {
                    hoverOutline.isHidden = true
                }
            } else {
                hoverOutline.strokeColor = accent.withAlphaComponent(0.8).cgColor
                hoverOutline.lineWidth = 1.5
                if let id = hoveredID, !selection.contains(id), let item = item(with: id) {
                    let r = toScreen(item.visualFrame).insetBy(dx: -0.75, dy: -0.75)
                    if r.intersects(visibleBounds) {
                        let cr = min(objectCornerRadius + 0.75, r.width / 2, r.height / 2)
                        hoverOutline.path = roundedRectPath(r, radius: cr, mask: cornerMask(for: item))
                        hoverOutline.isHidden = false
                    } else {
                        hoverOutline.isHidden = true
                    }
                } else {
                    hoverOutline.isHidden = true
                }
            }
        }
        updatePlayheadLines()
    }

    // MARK: - Chains (clips back to back)

    /// Chains of clips placed end-to-end on the same track containing at least one clip in `targetIDs`.
    /// Uses rounded-Y bucketing so chain lookup stays O(N) instead of O(N²).
    private func clipChains(containing targetIDs: Set<UUID>) -> [[CanvasItem]] {
        guard !targetIDs.isEmpty else { return [] }
        let ready = items.filter { $0.state == .ready && $0.duration > 0 }
        guard !ready.isEmpty else { return [] }

        var byMinY: [Int: [CanvasItem]] = [:]
        byMinY.reserveCapacity(ready.count)
        for c in ready {
            let bucket = Int(c.frame.minY.rounded())
            byMinY[bucket, default: []].append(c)
        }

        func next(_ a: CanvasItem) -> CanvasItem? {
            let base = Int(a.frame.minY.rounded())
            for bucket in (base - 1)...(base + 1) {
                guard let candidates = byMinY[bucket] else { continue }
                if let match = candidates.first(where: {
                    $0 !== a && abs($0.frame.minX - a.frame.maxX) < 0.08 && abs($0.frame.minY - a.frame.minY) < 0.5
                }) {
                    return match
                }
            }
            return nil
        }

        func prev(_ a: CanvasItem) -> CanvasItem? {
            let base = Int(a.frame.minY.rounded())
            for bucket in (base - 1)...(base + 1) {
                guard let candidates = byMinY[bucket] else { continue }
                if let match = candidates.first(where: {
                    $0 !== a && abs(a.frame.minX - $0.frame.maxX) < 0.08 && abs(a.frame.minY - $0.frame.minY) < 0.5
                }) {
                    return match
                }
            }
            return nil
        }

        var visited = Set<UUID>()
        var chains: [[CanvasItem]] = []
        for seed in ready where targetIDs.contains(seed.id) && !visited.contains(seed.id) {
            var start = seed
            var backSeen: Set<UUID> = [start.id]
            while let p = prev(start), !backSeen.contains(p.id) {
                start = p
                backSeen.insert(p.id)
            }
            var chain = [start]
            var seen: Set<UUID> = [start.id]
            while let n = next(chain.last!), !seen.contains(n.id) {
                chain.append(n)
                seen.insert(n.id)
            }
            for c in chain { visited.insert(c.id) }
            chains.append(chain)
        }
        return chains
    }

    /// Clips connected to `item`: end-to-end chain on the same track plus clips
    /// stacked directly above/below (layers). This is what plays together.
    func component(of item: CanvasItem) -> [CanvasItem] {
        let ready = items.filter { $0.state == .ready && $0.duration > 0 }
        guard ready.contains(where: { $0 === item }) else { return [item] }
        func linked(_ a: CanvasItem, _ b: CanvasItem) -> Bool {
            let f = a.frame, g = b.frame
            let sameRow = abs(f.minY - g.minY) < 0.5 && (abs(f.maxX - g.minX) < 0.08 || abs(g.maxX - f.minX) < 0.08)
            let overlapX = f.minX < g.maxX - 0.01 && g.minX < f.maxX - 0.01
            let stacked = overlapX && (abs(f.maxY - g.minY) < 0.5 || abs(g.maxY - f.minY) < 0.5)
            return sameRow || stacked
        }
        var result = [item]
        var queue = [item]
        while let cur = queue.popLast() {
            for other in ready where !result.contains(where: { $0 === other }) && linked(cur, other) {
                result.append(other)
                queue.append(other)
            }
        }
        return result
    }

    /// Clip whose video is visible in preview at world coordinate x: among stacked clips,
    /// the topmost wins (like the top track in an NLE).
    private func visibleClip(for item: CanvasItem, atWorldX x: CGFloat) -> CanvasItem {
        component(of: item)
            .filter { $0.kind == .video && $0.frame.minX <= x && x <= $0.frame.maxX }
            .min { ($0.frame.minY, -$0.frame.minX) < ($1.frame.minY, -$1.frame.minX) } ?? item
    }

    /// Another clip sits directly underneath this clip (layer stack).
    private func hasClipBelow(_ item: CanvasItem) -> Bool {
        ensureTopologyCache()
        return cachedHasClipBelow.contains(item.id)
    }

    /// Where the clip starts in its chain and how long the entire chain lasts.
    private func chainContext(_ item: CanvasItem) -> (offset: Double, total: Double) {
        for chain in clipChains(containing: [item.id]) where chain.contains(where: { $0 === item }) {
            var offset = 0.0
            for c in chain { if c === item { break }; offset += c.duration }
            return (offset, chain.reduce(0) { $0 + $1.duration })
        }
        return (0, item.duration)
    }

    private func prepareDisplay(for item: CanvasItem) {
        let ctx = chainContext(item)
        miniPlayer.displayOffset = ctx.offset
        miniPlayer.displayTotal = ctx.total
    }

    // MARK: - Razor

    /// Double-click: split the clip into two pieces at the frame under the cursor.
    private func razor(_ item: CanvasItem, atWorldX x: CGFloat) {
        let t = clipTime(item, worldX: x)
        let oneFrame = 1 / ProjectSettings.shared.frameRate.fps
        guard t >= oneFrame - 1e-6, item.duration - t >= oneFrame - 1e-6 else { NSSound.beep(); return }
        stopPlayback()
        miniPlayer.detach(itemID: item.id) // left piece changed length — reattach
        let undoState = snapshot()
        guard let right = item.split(at: t),
              let index = items.firstIndex(where: { $0 === item }) else { return }
        items.insert(right, at: index + 1)
        registry[right.id] = right
        recordUndo(undoState, name: "Split")
        for i in groups.indices where groups[i].members.contains(item.id) { groups[i].members.insert(right.id) }
        noAnimation {
            if item.layer.superlayer === worldLayer {
                worldLayer.insertSublayer(right.layer, above: item.layer)
            }
        }
        selection = [right.id]
        playhead = (right.id, 0)
        noAnimation { updateOverlay() }
        updateFilmstrips()
        updateHover()
    }

    /// Ripple trim start of the clip at the playhead (`Q`): removes left of playhead and closes the gap.
    @objc func trimStartToPlayhead(_ sender: Any?) {
        rippleTrimToPlayhead(trimStart: true)
    }

    /// Ripple trim end of the clip at the playhead (`E`): removes right of playhead and closes the gap.
    @objc func trimEndToPlayhead(_ sender: Any?) {
        rippleTrimToPlayhead(trimStart: false)
    }

    private func rippleTrimToPlayhead(trimStart: Bool) {
        guard let ph = playhead,
              let item = self.item(with: ph.itemID),
              item.state == .ready,
              !item.isTimeline,
              !isLocked(item) else { return }

        let rate = ProjectSettings.shared.frameRate
        let oneFrame = 1.0 / rate.fps
        let t = rate.quantize(min(max(ph.time, 0), item.duration))

        let removedSeconds: Double
        let newDuration: Double
        if trimStart {
            removedSeconds = t
            newDuration = item.duration - t
        } else {
            removedSeconds = item.duration - t
            newDuration = t
        }
        guard removedSeconds >= oneFrame - 1e-6 && newDuration >= oneFrame - 1e-6 else {
            NSSound.beep()
            return
        }

        stopPlayback()
        miniPlayer.detach(itemID: item.id)
        let undoState = snapshot()
        let oldMaxX = item.frame.maxX
        let playheadX = item.frame.minX + CGFloat(t) * Timeline.secondWidth
        let removedWidth = CGFloat(removedSeconds) * Timeline.secondWidth

        var downstream: [CanvasItem] = []
        let minFloorX: CGFloat
        let stationary: [CanvasItem]

        if let block = ownerTimeline(of: item) {
            let attached = attachedClips(to: block)
            let itemLayer = inferLayer(of: item, on: block)
            if itemLayer == 0 {
                downstream = attached.filter { clip in
                    guard clip !== item else { return false }
                    if inferLayer(of: clip, on: block) == 0 {
                        return clip.frame.minX >= oldMaxX - 0.08
                    } else {
                        return clip.frame.minX >= playheadX - 0.08
                    }
                }
            } else {
                downstream = attached.filter { $0 !== item && inferLayer(of: $0, on: block) == itemLayer && $0.frame.minX >= oldMaxX - 0.08 }
            }
            minFloorX = block.frame.maxX
            stationary = attached.filter { c in c !== item && !downstream.contains(where: { $0 === c }) }
        } else {
            let candidates = items
                .filter {
                    $0 !== item &&
                    !$0.isTimeline &&
                    $0.state == .ready &&
                    $0.frame.minY < item.frame.maxY - 0.5 &&
                    $0.frame.maxY > item.frame.minY + 0.5 &&
                    ownerTimeline(of: $0) == nil &&
                    $0.frame.minX >= oldMaxX - 0.5
                }
                .sorted { $0.frame.minX < $1.frame.minX }
            var cursorX = oldMaxX
            for clip in candidates {
                if abs(clip.frame.minX - cursorX) <= 0.5 {
                    downstream.append(clip)
                    cursorX = clip.frame.maxX
                } else {
                    break
                }
            }
            minFloorX = -.greatestFiniteMagnitude
            stationary = []
        }

        if trimStart {
            item.trim(sourceStart: item.sourceStart + removedSeconds, duration: newDuration, minX: item.frame.minX)
        } else {
            item.trim(sourceStart: item.sourceStart, duration: newDuration, minX: item.frame.minX)
        }

        var processed: [CanvasItem] = [item] + stationary
        let sortedDownstream = downstream.sorted {
            if abs($0.frame.minX - $1.frame.minX) > 0.0001 { return $0.frame.minX < $1.frame.minX }
            return $0.frame.minY < $1.frame.minY
        }
        for clip in sortedDownstream {
            let prevRowMaxX = processed
                .filter { $0.frame.minY < clip.frame.maxY - 0.5 && $0.frame.maxY > clip.frame.minY + 0.5 && $0.frame.minX < clip.frame.minX }
                .map(\.frame.maxX)
                .max() ?? -.greatestFiniteMagnitude
            let targetX = max(minFloorX, prevRowMaxX, clip.frame.minX - removedWidth)
            if abs(targetX - clip.frame.origin.x) > 0.0001 {
                clip.frame.origin.x = targetX
            }
            processed.append(clip)
        }

        recordUndo(undoState, name: trimStart ? "Trim Start to Playhead" : "Trim End to Playhead")

        if trimStart {
            playhead = (item.id, 0)
        } else if let nextClip = sortedDownstream.first(where: {
            abs($0.frame.minX - item.frame.maxX) <= 0.5 &&
            $0.frame.minY < item.frame.maxY - 0.5 &&
            $0.frame.maxY > item.frame.minY + 0.5
        }) {
            playhead = (nextClip.id, 0)
        } else {
            playhead = (item.id, max(0, item.duration - oneFrame))
        }

        noAnimation { updateOverlay() }
        updateFilmstrips()
        updatePlayheadLines()
        if let newPH = playhead,
           let target = self.item(with: newPH.itemID),
           target.kind == .video || ownerTimeline(of: target) != nil || component(of: target).contains(where: { $0.kind == .video }) {
            scrubOrWarmSequence(clip: target, at: newPH.time)
        }
        refreshActiveSubtitle()
        updateHover()
    }

    // MARK: - Playhead (yellow line)

    /// Time inside the clip at world x, snapped to project frames.
    private func clipTime(_ item: CanvasItem, worldX x: CGFloat) -> Double {
        let rate = ProjectSettings.shared.frameRate
        let raw = Double((x - item.frame.minX) / item.frame.width) * item.duration
        let lastFrame = rate.quantize(max(0, item.duration - 1 / rate.fps))
        return min(rate.quantize(min(max(raw, 0), item.duration)), lastFrame)
    }

    private func lineRect(_ item: CanvasItem, time: Double, width: CGFloat) -> CGRect {
        let r = toScreen(item.frame)
        let f = item.duration > 0 ? CGFloat(time / item.duration) : 0
        let x = r.minX + r.width * min(max(f, 0), 1)
        var top = r.minY, bottom = r.maxY
        if let g = groupOf(item.id), let header = groupHeaderRect(g) {
            // Clip in a group: line spans the full group height — from the ruler (when visible)
            // through the header down to the lowest clip.
            let frames = items.filter { g.members.contains($0.id) }.map(\.frame)
            if let first = frames.first { bottom = toScreen(frames.dropFirst().reduce(first) { $0.union($1) }).maxY }
            let rulerShown = g.id == editingGroupID || !rulerActiveIDs().isDisjoint(with: g.members)
            top = header.minY - (rulerShown ? rulerGap + rulerHeight : 0)
        }
        // Clip on a timeline track: line also extends into its permanent ruler.
        if let tl = timelineRulers().first(where: { $0.clips.contains { $0 === item } }) {
            top = min(top, tl.rect.minY)
        }
        return CGRect(x: (x - width / 2).rounded(), y: top, width: width, height: bottom - top)
    }

    private func updatePlayheadLines() {
        noAnimation {
            if let ph = playhead, let item = item(with: ph.itemID) {
                playheadLine.frame = lineRect(item, time: ph.time, width: 2)
                playheadLine.isHidden = false
            } else {
                playheadLine.isHidden = true
            }

            if hoveredEdge == nil, case .none = drag, !spaceHeld,
               let id = hoveredID, let item = item(with: id), item.state == .ready, item.duration > 0,
               let p = lastMouse {
                hoverLine.frame = lineRect(item, time: clipTime(item, worldX: toWorld(p).x), width: 1)
                hoverLine.isHidden = false
            } else {
                hoverLine.isHidden = true
            }
        }
        if miniPlayer.isPlaying {
            let anchor: CGRect
            if !playheadLine.isHidden {
                anchor = playheadLine.frame
            } else if let topClip = playingChain.min(by: { $0.frame.minY < $1.frame.minY }) {
                let r = toScreen(topClip.frame)
                anchor = CGRect(x: r.minX, y: r.minY, width: 2, height: r.height)
            } else {
                anchor = CGRect(origin: viewCenter, size: .zero)
            }
            miniPlayer.updatePlaybackLayout(anchorRect: anchor, bounds: bounds)
        }
    }

    /// Space or Play button: play in preview from the yellow playhead / stop.
    private func togglePlayback() {
        if miniPlayer.isPlaying || playbackTask != nil {
            stopPlayback()
            updatePlayheadLines()
            return
        }
        // If the yellow playhead is set, always play from it.
        if let ph = playhead, let item = item(with: ph.itemID),
           item.state == .ready, item.duration > 0 {
            startPlayback(item: item, at: ph.time)
            return
        }
        // Otherwise, if a Timeline block is selected, play its track from the start.
        if let block = items.first(where: { $0.isTimeline && selection.contains($0.id) }) {
            startTimelinePlayback(block)
            return
        }
        NSSound.beep()
    }

    private func startPlayback(item: CanvasItem, at time: Double) {
        let clips: [CanvasItem]
        let x0: CGFloat
        let name: String
        if let owner = ownerTimeline(of: item) {
            x0 = owner.frame.maxX
            clips = attachedClips(to: owner).filter { $0.frame.maxX > x0 + 0.01 }
            name = owner.name
        } else {
            clips = component(of: item)
            x0 = clips.map { $0.frame.minX }.min() ?? item.frame.minX
            let first = clips.min { $0.frame.minX < $1.frame.minX } ?? item
            name = clips.count == 1 ? first.name : "\(first.name) + \(clips.count - 1) more"
        }
        guard !clips.isEmpty else { NSSound.beep(); return }
        let total = Double(((clips.map { $0.frame.maxX }.max() ?? item.frame.maxX) - x0) / Timeline.secondWidth)
        let at = max(0, Double((item.frame.minX - x0) / Timeline.secondWidth) + time)
        // Playhead is at the very end — start from the beginning.
        let start = at >= total - 1 / ProjectSettings.shared.frameRate.fps ? 0 : at
        play(clips, originX: x0, from: start, name: name)
    }

    /// Click on a Timeline block: place the yellow playhead at the start of its track — on the clip
    /// visible at the first moment (topmost video among layers, otherwise audio).
    private func movePlayheadToTimelineStart(_ block: CanvasItem) {
        let x0 = block.frame.maxX
        let covering = attachedClips(to: block).filter { $0.frame.minX <= x0 + 0.01 && x0 < $0.frame.maxX - 0.01 }
        let pool = covering.contains { $0.kind == .video } ? covering.filter { $0.kind == .video } : covering
        guard let clip = pool.min(by: { $0.frame.minY < $1.frame.minY }) else { return }
        let local = max(0, Double((x0 - clip.frame.minX) / Timeline.secondWidth))
        playhead = (clip.id, local)
        updatePlayheadLines()
        refreshActiveSubtitle(item: clip, localTime: local)

        guard !miniPlayer.isPlaying, playbackTask == nil,
              clip.kind == .video || ownerTimeline(of: clip) != nil || component(of: clip).contains(where: { $0.kind == .video }) else {
            return
        }
        scrubOrWarmSequence(clip: clip, at: local)
    }

    /// Track of a Timeline block from the very beginning: time 0 is the block's right edge (same as export).
    private func startTimelinePlayback(_ block: CanvasItem) {
        let x0 = block.frame.maxX
        let clips = attachedClips(to: block).filter { $0.frame.maxX > x0 + 0.01 }
        guard !clips.isEmpty else { NSSound.beep(); return }
        play(clips, originX: x0, from: 0, name: block.name)
    }

    private func sequenceKey(layers: [SequenceBuilder.Layer], fps: Double) -> [SequenceClipKey] {
        layers.sorted(by: { ($0.start, $0.order) < ($1.start, $1.order) }).map { layer in
            let item = layer.item
            return SequenceClipKey(
                id: item.id,
                start: (layer.start * 10000).rounded() / 10000,
                order: layer.order,
                sourceStart: (item.sourceStart * 10000).rounded() / 10000,
                duration: (item.duration * 10000).rounded() / 10000,
                audioZero: item.audio.map { ($0.zero * 10000).rounded() / 10000 },
                audioStart: item.audio.map { ($0.rangeStart * 10000).rounded() / 10000 },
                audioEnd: item.audio.map { ($0.rangeEnd * 10000).rounded() / 10000 },
                audioGainDB: (item.audioGainDB * 1000).rounded() / 1000,
                audioFadeIn: item.audioFadeInSeconds.map { ($0 * 10000).rounded() / 10000 },
                audioFadeOut: item.audioFadeOutSeconds.map { ($0 * 10000).rounded() / 10000 },
                audioCrossfadeFrames: ProjectSettings.shared.audioCrossfadeFrames,
                fps: fps
            )
        }
    }

    /// Show a clip frame via the cached composition (and warm it up ahead of time
    /// if not built yet — so the very first Space press starts immediately).
    private func scrubOrWarmSequence(clip: CanvasItem, at localTime: Double) {
        let clips: [CanvasItem]
        let x0: CGFloat
        let name: String
        if let owner = ownerTimeline(of: clip) {
            x0 = owner.frame.maxX
            clips = attachedClips(to: owner).filter { $0.frame.maxX > x0 + 0.01 }
            name = owner.name
        } else {
            clips = component(of: clip)
            x0 = clips.map { $0.frame.minX }.min() ?? clip.frame.minX
            let first = clips.min { $0.frame.minX < $1.frame.minX } ?? clip
            name = clips.count == 1 ? first.name : "\(first.name) + \(clips.count - 1) more"
        }
        guard !clips.isEmpty else { return }
        let rate = ProjectSettings.shared.frameRate
        let layers = clips.map {
            SequenceBuilder.Layer(item: $0, start: Double(($0.frame.minX - x0) / Timeline.secondWidth), order: $0.frame.minY)
        }
        let key = sequenceKey(layers: layers, fps: rate.fps)
        let compTime = max(0, Double((clip.frame.minX - x0) / Timeline.secondWidth) + localTime)

        if let cached = cachedSequence, cached.key == key {
            warmSequenceTask?.cancel()
            warmSequenceTask = nil
            previewPanel?.setAspect(cached.result.aspect)
            miniPlayer.scrubSequence(cached.result.playerItem, name: name, to: compTime,
                                     total: cached.result.total, aspect: cached.result.aspect, bounds: bounds)
            refreshActiveSubtitle(item: clip, localTime: localTime)
            return
        }

        refreshActiveSubtitle(item: clip, localTime: localTime)
        warmSequenceTask?.cancel()
        warmSequenceTask = Task { [weak self] in
            let built = await SequenceBuilder.build(layers, fps: rate.fps)
            guard let self, !Task.isCancelled, let built else { return }
            self.warmSequenceTask = nil
            self.cachedSequence = CachedSequence(key: key, result: built)
            guard !self.miniPlayer.isPlaying, self.playbackTask == nil,
                  let ph = self.playhead, let phClip = self.item(with: ph.itemID),
                  clips.contains(where: { $0 === phClip }) else { return }
            let target = max(0, Double((phClip.frame.minX - x0) / Timeline.secondWidth) + ph.time)
            self.previewPanel?.setAspect(built.aspect)
            self.miniPlayer.scrubSequence(built.playerItem, name: name, to: target,
                                          total: built.total, aspect: built.aspect, bounds: self.bounds)
        }
    }

    /// Build clips into a composition (time 0 = world x `originX`) and play in preview from `start`.
    private func play(_ clips: [CanvasItem], originX x0: CGFloat, from start: Double, name: String) {
        stopPlayback()
        warmSequenceTask?.cancel()
        warmSequenceTask = nil
        let rate = ProjectSettings.shared.frameRate
        let layers = clips.map {
            SequenceBuilder.Layer(item: $0, start: Double(($0.frame.minX - x0) / Timeline.secondWidth), order: $0.frame.minY)
        }
        let key = sequenceKey(layers: layers, fps: rate.fps)
        if let cached = cachedSequence, cached.key == key {
            startBuiltSequence(cached.result, clips: clips, originX: x0, from: start, name: name)
            return
        }
        playbackTask = Task { [weak self] in
            let built = await SequenceBuilder.build(layers, fps: rate.fps)
            guard let self, !Task.isCancelled else { return }
            playbackTask = nil
            guard let built else { NSSound.beep(); return }
            cachedSequence = CachedSequence(key: key, result: built)
            startBuiltSequence(built, clips: clips, originX: x0, from: start, name: name)
        }
    }

    private func startBuiltSequence(_ built: SequenceBuilder.Result, clips: [CanvasItem],
                                    originX x0: CGFloat, from start: Double, name: String) {
        playingChain = clips
        playingOriginX = x0
        needsDisplay = true // playing clips ruler appears
        previewPanel?.setAspect(built.aspect)
        miniPlayer.playSequence(built.playerItem, name: name, total: built.total,
                                aspect: built.aspect, hasVideo: built.videoComposition != nil, from: start)
        updatePlayheadLines()
    }

    func stopPlayback() {
        needsDisplay = true // playing chain ruler hides
        playbackTask?.cancel()
        playbackTask = nil
        miniPlayer.stop()
        playingChain = []
    }

    /// Which clip is shown at composition time `t` (topmost among overlapping ones)
    /// and the local time inside it. Nil if no clip covers that moment.
    private func locate(compositionTime t: Double) -> (CanvasItem, Double)? {
        let x = playingOriginX + CGFloat(t) * Timeline.secondWidth
        let covering = playingChain.filter { c in
            items.contains { $0 === c } && c.frame.minX <= x + 0.001 && x < c.frame.maxX + 0.001
        }
        // Playhead tracks the video currently on screen; where there is no video, tracks audio.
        let pool = covering.contains { $0.kind == .video } ? covering.filter { $0.kind == .video } : covering
        guard let top = pool.min(by: { ($0.frame.minY, -$0.frame.minX) < ($1.frame.minY, -$1.frame.minX) }) else { return nil }
        return (top, min(max(Double((x - top.frame.minX) / Timeline.secondWidth), 0), top.duration))
    }

    private func clearPlayhead() {
        stopPlayback()
        playhead = nil
        clearActiveSubtitle()
        updatePlayheadLines()
    }

    private func clearActiveSubtitle() {
        miniPlayer.setSubtitle(nil)
        previewPanel?.setSubtitle(nil)
        fullscreenWindow?.setSubtitle(nil)
    }

    private func subtitleScope(for clip: CanvasItem) -> [CanvasItem] {
        if !playingChain.isEmpty && playingChain.contains(where: { $0 === clip }) {
            return playingChain
        }
        return items
    }

    /// Update subtitle text on the video viewport and floating preview.
    func refreshActiveSubtitle(item explicitItem: CanvasItem? = nil, localTime explicitLocal: Double? = nil) {
        guard ProjectSettings.shared.showSubtitles else {
            clearActiveSubtitle()
            return
        }
        let target: (CanvasItem, Double)?
        if let explicitItem, let explicitLocal {
            target = (explicitItem, explicitLocal)
        } else if let ph = playhead, let clip = item(with: ph.itemID) {
            target = (clip, ph.time)
        } else {
            target = nil
        }

        var text: String? = nil
        if let (clip, local) = target {
            let worldX = clip.frame.minX + Timeline.width(forSeconds: local)
            let scope = subtitleScope(for: clip)
            var filtered = scope.filter { other in
                other === clip || (
                    other.state == .ready && !other.isTimeline && other.duration > 0
                        && other.frame.minX <= worldX + 0.01 && worldX <= other.frame.maxX + 0.01
                )
            }
            if !filtered.contains(where: { $0 === clip }) {
                filtered.append(clip)
            }
            let snapshots = filtered.map(SubtitleClipSnapshot.init(item:))
            text = SubtitleResolver.resolve(activeID: clip.id, localTime: local, pool: snapshots)
        }
        miniPlayer.setSubtitle(text)
        previewPanel?.setSubtitle(text)
        fullscreenWindow?.setSubtitle(text)
    }

    // MARK: - Hover & mini player

    private func timelineRulerHit(screen p: CGPoint) -> TimelineRuler? {
        timelineRulers().first { $0.rect.contains(p) }
    }

    private func clipOnRuler(_ ruler: TimelineRuler, atWorldX x: CGFloat) -> CanvasItem? {
        let covering = ruler.clips.filter { $0.state == .ready && $0.duration > 0 && x >= $0.frame.minX && x <= $0.frame.maxX }
        if !covering.isEmpty {
            let pool = covering.contains { $0.kind == .video } ? covering.filter { $0.kind == .video } : covering
            if let top = pool.min(by: { $0.frame.minY < $1.frame.minY }) {
                return top
            }
        }
        return ruler.clips
            .filter { $0.state == .ready && $0.duration > 0 }
            .min(by: {
                let d0 = min(abs(x - $0.frame.minX), abs(x - $0.frame.maxX))
                let d1 = min(abs(x - $1.frame.minX), abs(x - $1.frame.maxX))
                return d0 < d1
            })
    }

    private func scrubPlayhead(on ruler: TimelineRuler, atWorldX x: CGFloat, restartIfPlaying: Bool) {
        guard let clip = clipOnRuler(ruler, atWorldX: x) else { return }
        let clampedX = min(max(x, clip.frame.minX), clip.frame.maxX)
        let t = clipTime(clip, worldX: clampedX)
        playhead = (clip.id, t)
        if restartIfPlaying, miniPlayer.isPlaying || playbackTask != nil {
            startPlayback(item: clip, at: t)
        } else if !miniPlayer.isPlaying,
                  clip.kind == .video || ownerTimeline(of: clip) != nil || component(of: clip).contains(where: { $0.kind == .video }) {
            scrubOrWarmSequence(clip: clip, at: t)
        }
        updatePlayheadLines()
    }

    func updateHover() {
        guard case .none = drag, let p = lastMouse, !spaceHeld,
              window?.isKeyWindow == true, bounds.contains(p) else {
            if hoveredID != nil { hoveredID = nil; updateOutlines(); updateCursor() }
            hoveredEdge = nil
            miniPlayer.setHovered(false)
            miniPlayer.hide()
            if !miniPlayer.isPlaying { refreshActiveSubtitle() }
            updatePlayheadLines()
            return
        }

        // Hovering the viewport itself: show Play/Pause button and ignore clips underneath.
        if miniPlayer.hitTest(screen: p) {
            miniPlayer.setHovered(true)
            var cursorChanged = false
            if hoveredID != nil { hoveredID = nil; updateOutlines(); cursorChanged = true }
            if hoveredEdge != nil { hoveredEdge = nil; cursorChanged = true }
            if cursorChanged { updateCursor() }
            updatePlayheadLines()
            return
        }
        miniPlayer.setHovered(false)

        // Hovering the black timeline ruler — show thin yellow playhead preview line.
        if let ruler = timelineRulerHit(screen: p) {
            var cursorChanged = false
            if hoveredID != nil { hoveredID = nil; updateOutlines(); cursorChanged = true }
            if hoveredEdge != nil { hoveredEdge = nil; cursorChanged = true }
            if cursorChanged { updateCursor() }
            let w = toWorld(p)
            if let clip = clipOnRuler(ruler, atWorldX: w.x) {
                let t = clipTime(clip, worldX: min(max(w.x, clip.frame.minX), clip.frame.maxX))
                noAnimation {
                    hoverLine.frame = lineRect(clip, time: t, width: 1)
                    hoverLine.isHidden = false
                }
                if !miniPlayer.isPlaying, playhead == nil {
                    if clip.kind == .video {
                        let fraction = clip.duration > 0 ? min(max(t / clip.duration, 0), 1) : 0
                        prepareDisplay(for: clip)
                        miniPlayer.show(item: clip, fraction: fraction, cursor: p, bounds: bounds)
                    }
                    if w.x >= clip.frame.minX && w.x <= clip.frame.maxX {
                        refreshActiveSubtitle(item: clip, localTime: t)
                    } else {
                        clearActiveSubtitle()
                    }
                }
            } else if !miniPlayer.isPlaying, playhead == nil {
                clearActiveSubtitle()
            }
            if let ph = playhead, let item = item(with: ph.itemID) {
                noAnimation {
                    playheadLine.frame = lineRect(item, time: ph.time, width: 2)
                    playheadLine.isHidden = false
                }
            }
            return
        }

        if !isTrimEditMode, let hit = edgeHit(screen: p) {
            hoveredEdge = (hit.item.id, hit.edge)
            if hoveredID != hit.item.id { hoveredID = hit.item.id; updateOutlines() }
            miniPlayer.hide()
            if !miniPlayer.isPlaying { refreshActiveSubtitle() }
            updateCursor()
            updatePlayheadLines()
            return
        }
        if hoveredEdge != nil { hoveredEdge = nil; updateCursor() }

        let w = toWorld(p)
        let hit = hitTest(world: w)
        if hit?.id != hoveredID {
            hoveredID = hit?.id
            updateOutlines()
            updateCursor()
        }
        updatePlayheadLines()
        if miniPlayer.isPlaying || playhead != nil { return } // while playing or playhead is set, hover does not reset AVPlayer composition
        if let item = hit, item.state == .ready, item.duration > 0, item.kind == .video {
            // Where clips are stacked, preview shows the topmost video.
            let shown = visibleClip(for: item, atWorldX: w.x)
            let fraction = Double((w.x - shown.frame.minX) / shown.frame.width)
            prepareDisplay(for: shown)
            let frac = min(max(fraction, 0), 1)
            miniPlayer.show(item: shown, fraction: frac, cursor: p, bounds: bounds)
            refreshActiveSubtitle(item: shown, localTime: frac * shown.duration)
        } else {
            miniPlayer.hide()
            refreshActiveSubtitle()
        }
    }

    @objc private func clipNamesVisibilityChanged(_ note: Notification) {
        noAnimation { updateOverlay() }
    }

    @objc private func subtitlesVisibilityChanged(_ note: Notification) {
        refreshActiveSubtitle()
    }

    @objc private func frameRateChanged(_ note: Notification) {
        needsDisplay = true
        updatePlayheadLines()
    }

    @objc private func windowKeyChanged(_ note: Notification) {
        guard (note.object as? NSWindow) === window else { return }
        updateHover()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect, .cursorUpdate],
            owner: self))
    }

    override func cursorUpdate(with event: NSEvent) { updateCursor() }

    private func updateCursor() {
        if case .pan = drag { NSCursor.closedHand.set() }
        else if spaceHeld { NSCursor.openHand.set() }
        else if case .resize = drag { NSCursor.resizeUpDown.set() }
        else if case .trim = drag { NSCursor.resizeLeftRight.set() }
        else if case .slip = drag { NSCursor.resizeLeftRight.set() }
        else if isTrimEditMode, let id = hoveredID, let item = item(with: id), item.state == .ready, !isLocked(item) {
            NSCursor.resizeLeftRight.set()
        }
        else if let e = hoveredEdge?.edge { (e.isTrim ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).set() }
        else { NSCursor.arrow.set() }
    }

    @objc func toggleTrimEditMode(_ sender: Any?) {
        guard isIdle else { NSSound.beep(); return }
        isTrimEditMode.toggle()
        hoveredEdge = nil
        onTrimEditModeChange?(isTrimEditMode)
        updateCursor()
        updateHover()
        updateOutlines()
    }

    // MARK: - Mouse

    private func location(_ event: NSEvent) -> CGPoint {
        convert(event.locationInWindow, from: nil)
    }

    override func mouseMoved(with event: NSEvent) {
        lastMouse = location(event)
        updateHover()
    }

    override func mouseEntered(with event: NSEvent) {
        lastMouse = location(event)
        updateHover()
    }

    override func mouseExited(with event: NSEvent) {
        lastMouse = nil
        updateHover()
    }

    override func mouseDown(with event: NSEvent) {
        clearAIHighlights()
        stopCameraAnimation()
        window?.makeFirstResponder(self)
        let p = location(event)
        lastMouse = p

        if spaceHeld {
            spaceUsedForPan = true
            drag = .pan(last: p)
            updateCursor()
            miniPlayer.hide()
            return
        }

        // Click on the pinned viewport: Fullscreen / Play/Pause on the buttons, otherwise drag.
        if miniPlayer.hitTest(screen: p) {
            if miniPlayer.fullscreenHitTest(screen: p) {
                toggleFullscreenPreview(nil)
            } else if miniPlayer.playPauseHitTest(screen: p) {
                togglePlayback()
            } else {
                drag = .miniPlayer(offset: CGSize(
                    width: p.x - miniPlayer.layer.frame.minX,
                    height: p.y - miniPlayer.layer.frame.minY
                ))
            }
            return
        }

        // Click on the black timeline ruler — place the yellow playhead (and support scrubbing).
        if let ruler = timelineRulerHit(screen: p) {
            let w = toWorld(p)
            scrubPlayhead(on: ruler, atWorldX: w.x, restartIfPlaying: true)
            drag = .scrubRuler(ruler)
            noAnimation { updateOverlay() }
            return
        }

        if !isTrimEditMode, let hit = edgeHit(screen: p) {
            if !selection.contains(hit.item.id) { selection = [hit.item.id] }
            if hit.edge.isTrim {
                beginUndoableDrag("Trim")
                drag = .trim(beginTrim(hit.item, edge: hit.edge))
            } else {
                beginUndoableDrag("Resize Clip")
                drag = .resize(itemID: hit.item.id, edge: hit.edge)
            }
            miniPlayer.hide()
            if hit.edge.isTrim { showTrimFrame(hit.item, edge: hit.edge, cursor: p) } // show edge frame immediately
            noAnimation { updateOverlay() }
            return
        }

        let w = toWorld(p)
        if isTrimEditMode, groupHeaderHit(screen: p) == nil,
           let item = hitTest(world: w), !item.isTimeline, item.state == .ready, !isLocked(item),
           !(event.clickCount == 2 && groupOf(item.id).map({ $0.id != editingGroupID }) == true) {
            if !selection.contains(item.id) { selection = [item.id] }
            if playingChain.contains(where: { $0 === item }) { stopPlayback() }
            miniPlayer.detach(itemID: item.id)
            beginUndoableDrag("Slip Trim")
            drag = .slip(SlipState(
                itemID: item.id,
                startWorldX: w.x,
                initialSourceStart: item.sourceStart,
                duration: item.duration,
                minX: item.frame.minX
            ))
            miniPlayer.hide()
            showSlipFrame(item, delta: 0, cursor: p)
            updateCursor()
            noAnimation { updateOverlay() }
            return
        }
        if let group = groupHeaderHit(screen: p) {
            // Group header: click selects and drags the group, double-click opens it.
            clearPlayhead()
            if event.clickCount == 2 {
                enterGroup(group, selecting: nil)
            } else {
                exitGroupEditing()
                if event.modifierFlags.contains(.shift) { selection.formUnion(group.members) } else { selection = group.members }
                let origins = moveOrigins()
                let bases = moveTimelineBases(for: origins)
                beginUndoableDrag("Move")
                drag = .move(startWorld: w, origins: origins, timelineBases: bases)
            }
        } else if let item = hitTest(world: w) {
            if event.clickCount == 2 {
                if item.isTimeline { beginRename(item); return }
                // Double-click on a closed group opens it; otherwise razor cut.
                if let g = groupOf(item.id), g.id != editingGroupID {
                    enterGroup(g, selecting: item)
                } else {
                    razor(item, atWorldX: w.x)
                }
                return
            }
            // Clicking a clip outside the open group closes it.
            if let e = editingGroupID, groupOf(item.id)?.id != e { exitGroupEditing() }
            if item.state == .ready, item.duration > 0 {
                let t = clipTime(item, worldX: w.x)
                playhead = (item.id, t)
                if miniPlayer.isPlaying || playbackTask != nil { // playing — continue from here
                    startPlayback(item: item, at: t)
                } else if item.kind == .video || ownerTimeline(of: item) != nil || component(of: item).contains(where: { $0.kind == .video }) {
                    scrubOrWarmSequence(clip: item, at: t)
                }
                updatePlayheadLines()
            } else if item.isTimeline {
                movePlayheadToTimelineStart(item)
            }
            // A clip in a closed group selects the whole group; in an open group, only itself.
            let unit = selectionUnit(for: item)
            if event.modifierFlags.contains(.shift) {
                if unit.isSubset(of: selection) { selection.subtract(unit) } else { selection.formUnion(unit) }
            } else if !selection.contains(item.id) {
                selection = unit
            }
            if selection.contains(item.id) {
                let origins = moveOrigins()
                let bases = moveTimelineBases(for: origins)
                beginUndoableDrag("Move")
                drag = .move(startWorld: w, origins: origins, timelineBases: bases)
            }
        } else if let group = editingAreaHit(screen: p) {
            // Empty space inside an open group — selection marquee scoped to its clips.
            clearPlayhead()
            let base = event.modifierFlags.contains(.shift) ? selection : []
            selection = base
            drag = .marquee(start: p, base: base, limit: group.members)
        } else {
            clearPlayhead() // clicking empty canvas clears the yellow playhead
            exitGroupEditing()
            let base = event.modifierFlags.contains(.shift) ? selection : []
            selection = base
            drag = .marquee(start: p, base: base, limit: nil)
        }
        noAnimation { updateOverlay() }
    }

    override func mouseDragged(with event: NSEvent) {
        let p = location(event)
        lastMouse = p
        switch drag {
        case .pan(let last):
            offset.x += p.x - last.x
            offset.y += p.y - last.y
            drag = .pan(last: p)
            applyCamera(scaleChanged: false, interactiveMotion: true)
        case .move(let start, let origins, let timelineBases):
            miniPlayer.hide()
            let w = toWorld(p)
            let free = event.modifierFlags.contains(.command) // ⌘ disables snapping
            let delta = snappedMoveDelta(raw: CGSize(width: w.x - start.x, height: w.y - start.y),
                                         origins: origins, free: free)
            for item in items {
                if let o = origins[item.id] {
                    item.frame.origin = CGPoint(x: o.x + delta.width, y: o.y + delta.height)
                    if item.isTimeline, let base = timelineBases[item.id] {
                        item.timelineBaseY = base.baseY + delta.height
                        item.trackEnvelopeTop = base.envTop + delta.height
                        item.trackEnvelopeBottom = base.envBottom + delta.height
                    }
                }
            }
            if abs(delta.height) > 0.001 {
                for item in items where !item.isTimeline && origins[item.id] != nil && item.trackLayer != nil {
                    if let owner = ownerTimeline(of: item) {
                        if timelineBases[owner.id] == nil,
                           let layer = item.trackLayer,
                           !isTrackLayerConsistent(layer, frame: item.frame, on: owner) {
                            item.trackLayer = nil
                        }
                    } else {
                        item.trackLayer = nil
                    }
                }
            }
            noAnimation { updateOverlay() }
        case .resize(let id, let edge):
            guard let item = item(with: id) else { break }
            let w = toWorld(p)
            let y = event.modifierFlags.contains(.command) ? w.y : Timeline.snap(w.y)
            var f = item.frame
            switch edge {
            case .top:
                let top = min(y, f.maxY - Timeline.minClipHeight)
                f = CGRect(x: f.minX, y: top, width: f.width, height: f.maxY - top)
            case .bottom:
                let bottom = max(y, f.minY + Timeline.minClipHeight)
                f.size.height = bottom - f.minY
            case .left, .right:
                break // trimming is handled by .trim
            }
            item.frame = f
            noAnimation { updateOverlay() }
        case .trim(let st):
            guard let item = item(with: st.itemID) else { break }
            updateTrim(item, st, toWorldX: toWorld(p).x)
            showTrimFrame(item, edge: st.edge, cursor: p)
            noAnimation { updateOverlay() }
        case .slip(let st):
            guard let item = item(with: st.itemID) else { break }
            let fps = ProjectSettings.shared.frameRate.fps
            let rawDelta = Double((toWorld(p).x - st.startWorldX) / Timeline.secondWidth)
            let qDelta = (rawDelta * fps).rounded() / fps
            let maxStart = max(0, item.fileDuration - st.duration)
            let newStart = min(max(st.initialSourceStart - qDelta, 0), maxStart)
            item.trim(sourceStart: newStart, duration: st.duration, minX: st.minX)
            showSlipFrame(item, delta: newStart - st.initialSourceStart, cursor: p)
            noAnimation { updateOverlay() }
        case .marquee(let start, let base, let limit):
            let rect = CGRect(x: min(start.x, p.x), y: min(start.y, p.y),
                              width: abs(p.x - start.x), height: abs(p.y - start.y))
            let a = toWorld(rect.origin), b = toWorld(CGPoint(x: rect.maxX, y: rect.maxY))
            let world = CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y)
            let hit = Set(items.filter { $0.frame.intersects(world) }.map(\.id))
            if let limit {
                selection = base.union(hit.intersection(limit))
            } else {
                selection = base.union(expandToGroups(hit))
            }
            noAnimation {
                marqueeLayer.path = CGPath(rect: rect, transform: nil)
                marqueeLayer.isHidden = false
                updateOverlay()
            }
        case .miniPlayer(let off):
            miniPlayer.move(to: CGPoint(x: p.x - off.width, y: p.y - off.height), bounds: bounds)
        case .scrubRuler(let ruler):
            scrubPlayhead(on: ruler, atWorldX: toWorld(p).x, restartIfPlaying: true)
        case .none:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        var endedTrimOrSlip = false
        if case .trim(let st) = drag {
            miniPlayer.labelOverride = nil
            miniPlayer.detach(itemID: st.itemID) // next hover will reattach clip with updated bounds
            endedTrimOrSlip = true
        }
        if case .slip(let st) = drag {
            miniPlayer.labelOverride = nil
            miniPlayer.detach(itemID: st.itemID)
            endedTrimOrSlip = true
        }
        drag = .none
        if let pending = dragSnapshot {
            dragSnapshot = nil
            if pending.snapshot != snapshot() { recordUndo(pending.snapshot, name: pending.name) }
        }
        noAnimation { snapGuide.isHidden = true; marqueeLayer.isHidden = true }
        updateFilmstrips()
        if endedTrimOrSlip {
            cachedSequence = nil
            refreshActiveSubtitle()
            if let ph = playhead,
               let phClip = item(with: ph.itemID),
               phClip.kind == .video || ownerTimeline(of: phClip) != nil || component(of: phClip).contains(where: { $0.kind == .video }) {
                scrubOrWarmSequence(clip: phClip, at: ph.time)
            }
        }
        lastMouse = location(event)
        updateCursor()
        updateHover()
    }

    // Middle mouse button — pan.
    override func otherMouseDown(with event: NSEvent) {
        stopCameraAnimation()
        drag = .pan(last: location(event))
        updateCursor()
        miniPlayer.hide()
    }

    override func otherMouseDragged(with event: NSEvent) { mouseDragged(with: event) }
    override func otherMouseUp(with event: NSEvent) { mouseUp(with: event) }

    /// Trackpad: two fingers pan. ⌘/Ctrl + scroll (or mouse wheel) zooms toward cursor.
    override func scrollWheel(with event: NSEvent) {
        stopCameraAnimation()
        let p = location(event)
        lastMouse = p
        let precise = event.hasPreciseScrollingDeltas
        if event.modifierFlags.contains(.command) || event.modifierFlags.contains(.control) {
            let dy = precise ? event.scrollingDeltaY : event.scrollingDeltaY * 8
            zoom(to: scale * exp(dy * 0.01), around: p, interactiveMotion: true)
        } else {
            let k: CGFloat = precise ? 1 : 10
            offset.x += event.scrollingDeltaX * k
            offset.y += event.scrollingDeltaY * k
            applyCamera(scaleChanged: false, interactiveMotion: true)
        }
    }

    /// Trackpad pinch gesture.
    override func magnify(with event: NSEvent) {
        let p = location(event)
        lastMouse = p
        zoom(to: scale * (1 + event.magnification), around: p, interactiveMotion: true)
    }

    // MARK: - Keyboard

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) { super.keyDown(with: event); return }
        switch event.keyCode {
        case 49: // space
            if !event.isARepeat {
                spaceHeld = true
                spaceUsedForPan = false
                updateCursor()
                updateHover()
            }
        case 24, 69: // = and + on numeric keypad
            zoomIn(nil)
        case 27, 78: // - and - on numeric keypad
            zoomOut(nil)
        case 29 where flags.contains(.shift): // Shift+0
            zoomToActualSize(nil)
        case 18 where flags.contains(.shift): // Shift+1
            zoomToFit(nil)
        case 51, 117: // backspace, forward delete
            delete(nil)
        case 17 where !flags.contains(.shift): // T — jump to Timeline block (cycles if multiple)
            jumpToNextTimeline()
        case 12 where flags.intersection([.shift, .control, .option]).isEmpty: // Q — ripple trim start to playhead
            if !event.isARepeat { trimStartToPlayhead(nil) }
        case 13 where flags.intersection([.shift, .control, .option]).isEmpty: // W — toggle Trim Edit Mode
            if !event.isARepeat { toggleTrimEditMode(nil) }
        case 14 where flags.intersection([.shift, .control, .option]).isEmpty: // E — ripple trim end to playhead
            if !event.isARepeat { trimEndToPlayhead(nil) }
        case 35 where flags.intersection([.shift, .control, .option]).isEmpty: // P — floating preview
            if !event.isARepeat { togglePreview(nil) }
        case 3 where flags.intersection([.shift, .control, .option]).isEmpty: // F — fullscreen preview
            if !event.isARepeat { toggleFullscreenPreview(nil) }
        case 53: // esc: exit Trim Edit Mode, exit group editing (keeping it selected), or clear selection
            if isTrimEditMode {
                toggleTrimEditMode(nil)
                return
            }
            if let id = editingGroupID, let g = groups.first(where: { $0.id == id }) {
                exitGroupEditing()
                selection = g.members
            } else {
                selection.removeAll()
            }
            noAnimation { updateOverlay() }
        default:
            super.keyDown(with: event)
        }
    }

    override func keyUp(with event: NSEvent) {
        if event.keyCode == 49 {
            spaceHeld = false
            if !spaceUsedForPan { togglePlayback() }
            updateCursor()
            updateHover()
        } else {
            super.keyUp(with: event)
        }
    }

    // MARK: - Commands

    /// Clip targeted by a command: from the context menu or the sole selected clip.
    private func targetItem(_ sender: Any?) -> CanvasItem? {
        if let item = (sender as? NSMenuItem)?.representedObject as? CanvasItem { return item }
        guard selection.count == 1, let id = selection.first else { return nil }
        return item(with: id)
    }

    @objc func copy(_ sender: Any?) {
        var urls = items.filter { selection.contains($0.id) && !$0.isTimeline }.map(\.url)
        if urls.isEmpty, let item = targetItem(sender), !item.isTimeline { urls = [item.url] }
        guard !urls.isEmpty else { NSSound.beep(); return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects(urls as [NSURL]) // these are files — can also be pasted in Finder
    }

    /// Paste: right after a clip (context menu or single selected clip),
    /// at the right-click point on empty canvas, or at screen center.
    @objc func paste(_ sender: Any?) {
        let urls = videoURLs(from: NSPasteboard.general)
        guard !urls.isEmpty else { NSSound.beep(); return }
        let fcpxml = urls.filter(isFCPXML)
        let videos = urls.filter(isVideo)
        let pastePoint: CGPoint
        let afterItem: CanvasItem?
        if let item = targetItem(sender) {
            pastePoint = CGPoint(x: item.frame.maxX, y: item.frame.midY)
            afterItem = item
        } else if let p = ((sender as? NSMenuItem)?.representedObject as? NSValue)?.pointValue {
            pastePoint = p
            afterItem = nil
        } else {
            pastePoint = toWorld(viewCenter)
            afterItem = nil
        }
        if !videos.isEmpty {
            addVideos(videos, at: pastePoint, after: afterItem)
        }
        if !fcpxml.isEmpty {
            importFCPXMLsInteractive(fcpxml, at: pastePoint, focusOnSuccess: true)
        }
    }

    @objc func showClipInfo(_ sender: Any?) {
        guard let item = targetItem(sender), !item.isTimeline else { NSSound.beep(); return }
        infoPopover?.close()
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = ClipInfoViewController(item: item)
        var anchor = toScreen(item.frame).intersection(bounds)
        if anchor.isNull || anchor.isEmpty {
            anchor = CGRect(x: bounds.midX, y: bounds.midY, width: 1, height: 1)
        }
        miniPlayer.hide()
        popover.show(relativeTo: anchor, of: self, preferredEdge: .maxX)
        infoPopover = popover
    }

    // MARK: - Floating preview

    var isPreviewVisible: Bool { previewPanel?.isVisible == true }

    @objc func togglePreview(_ sender: Any?) {
        if isPreviewVisible { previewPanel?.close() } else { showPreview() }
    }

    private func showPreview() {
        let panel = previewPanel ?? makePreviewPanel()
        panel.setAspect(miniPlayer.currentAspect)
        panel.orderFront(nil)
        miniPlayer.showsOverlay = false
        miniPlayer.syncPreview()
    }

    private func makePreviewPanel() -> PreviewPanel {
        let panel = PreviewPanel(player: miniPlayer.player)
        panel.onRequestFullscreen = { [weak self] in
            self?.showFullscreenPreview()
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(previewWillClose),
            name: NSWindow.willCloseNotification, object: panel)
        previewPanel = panel
        return panel
    }

    @objc private func previewWillClose(_ note: Notification) {
        guard !isFullscreenPreviewVisible else { return }
        miniPlayer.showsOverlay = true
        if miniPlayer.isPlaying {
            updatePlayheadLines()
        } else {
            updateHover()
        }
    }

    // MARK: - Fullscreen preview

    var isFullscreenPreviewVisible: Bool { fullscreenWindow?.isVisible == true }

    @objc func toggleFullscreenPreview(_ sender: Any?) {
        if isFullscreenPreviewVisible {
            closeFullscreenPreview()
        } else {
            showFullscreenPreview()
        }
    }

    func showFullscreenPreview() {
        if isPreviewVisible {
            restorePreviewAfterFullscreen = true
            previewPanel?.orderOut(nil)
        } else {
            restorePreviewAfterFullscreen = false
        }
        miniPlayer.showsOverlay = false

        let fs: FullscreenPreviewWindow
        if let existing = fullscreenWindow {
            fs = existing
        } else {
            fs = FullscreenPreviewWindow(player: miniPlayer.player)
            fs.onTogglePlayback = { [weak self] in self?.togglePlayback() }
            fs.onRequestExit = { [weak self] in self?.closeFullscreenPreview() }
            fullscreenWindow = fs
        }

        fs.setPlaying(miniPlayer.isPlaying)
        fs.present(on: window?.screen ?? NSScreen.main)
        miniPlayer.syncPreview()
        refreshActiveSubtitle()
    }

    func closeFullscreenPreview() {
        fullscreenWindow?.orderOut(nil)
        if restorePreviewAfterFullscreen {
            restorePreviewAfterFullscreen = false
            previewPanel?.orderFront(nil)
            miniPlayer.showsOverlay = false
            miniPlayer.syncPreview()
        } else {
            miniPlayer.showsOverlay = true
        }
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(self)
        if miniPlayer.isPlaying {
            updatePlayheadLines()
        } else {
            updateHover()
        }
    }

    // MARK: - AI Activity HUD & Highlights

    func beginMCPActivity(tool: String) {
        activeMCPTools.append(tool)
        aiBadgeHideTask?.cancel()
        aiBadgeHideTask = nil
        noAnimation { updateAIOverlay() }
    }

    func endMCPActivity(tool: String, touchedIDs: Set<UUID>) {
        if let idx = activeMCPTools.lastIndex(of: tool) {
            activeMCPTools.remove(at: idx)
        }
        if !touchedIDs.isEmpty {
            let existingIDs = Set(items.map(\.id))
            aiHighlightedIDs.formUnion(touchedIDs)
            aiHighlightedIDs.formIntersection(existingIDs)
            aiHighlightClearTask?.cancel()
            aiHighlightClearTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(5.0))
                guard !Task.isCancelled, let self else { return }
                self.aiHighlightedIDs.removeAll()
                self.aiHighlightClearTask = nil
                self.noAnimation { self.updateOutlines() }
            }
            lastAIStatusText = "AI · \(tool) (\(touchedIDs.count) \(touchedIDs.count == 1 ? "item" : "items"))"
        }
        if activeTransaction != nil {
            resetTransactionTimeout()
        }
        if activeMCPTools.isEmpty {
            if activeTransaction != nil {
                aiBadgeHideTask?.cancel()
                aiBadgeHideTask = nil
            } else if lastAIStatusText != nil {
                aiBadgeHideTask?.cancel()
                aiBadgeHideTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(3.5))
                    guard !Task.isCancelled, let self else { return }
                    self.lastAIStatusText = nil
                    self.aiBadgeHideTask = nil
                    self.noAnimation { self.updateAIOverlay() }
                }
            }
        }
        noAnimation {
            updateAIOverlay()
            updateOutlines()
        }
    }

    func clearAIHighlights() {
        aiHighlightClearTask?.cancel()
        aiHighlightClearTask = nil
        guard !aiHighlightedIDs.isEmpty else { return }
        aiHighlightedIDs.removeAll()
        noAnimation { updateOutlines() }
    }

    private func updateAIOverlay() {
        let s = window?.backingScaleFactor ?? 2
        let text: String?
        let isTransactionIdle: Bool
        if let currentTool = activeMCPTools.last {
            text = "AI · \(currentTool)"
            isTransactionIdle = false
        } else if let tx = activeTransaction {
            text = "AI · editing (\(tx.name))"
            isTransactionIdle = true
        } else if let status = lastAIStatusText {
            text = status
            isTransactionIdle = false
        } else {
            text = nil
            isTransactionIdle = false
        }

        guard let badgeString = text, bounds.width > 120 else {
            aiBadgeLayer.isHidden = true
            return
        }

        let teal = NSColor(calibratedRed: 0.16, green: 0.84, blue: 0.78, alpha: 1)
        let amber = NSColor(calibratedRed: 0.98, green: 0.72, blue: 0.20, alpha: 1)
        let dotColor = isTransactionIdle ? amber : teal
        aiBadgeDot.backgroundColor = dotColor.cgColor
        aiBadgeLayer.borderColor = dotColor.withAlphaComponent(0.55).cgColor

        let font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        let textSize = (badgeString as NSString).size(withAttributes: [.font: font])
        let padLeft: CGFloat = 10
        let dotSize: CGFloat = 8
        let dotGap: CGFloat = 7
        let padRight: CGFloat = 12
        let badgeH: CGFloat = 24
        let badgeW = min(bounds.width - 24, ceil(padLeft + dotSize + dotGap + textSize.width + padRight))
        let badgeX = ((bounds.width - badgeW) / 2).rounded()
        let badgeY: CGFloat = 38

        aiBadgeLayer.isHidden = false
        aiBadgeLayer.frame = CGRect(x: badgeX, y: badgeY, width: badgeW, height: badgeH)
        aiBadgeDot.frame = CGRect(x: padLeft, y: (badgeH - dotSize) / 2, width: dotSize, height: dotSize)
        aiBadgeText.contentsScale = s
        aiBadgeText.string = badgeString
        let textH = ceil(textSize.height)
        aiBadgeText.frame = CGRect(
            x: padLeft + dotSize + dotGap,
            y: ((badgeH - textH) / 2).rounded(),
            width: max(0, badgeW - (padLeft + dotSize + dotGap + padRight)),
            height: textH
        )
    }

    // MARK: - Timeline transcript panel

    var isTranscriptPanelVisible: Bool { transcriptPanel?.isVisible == true }

    @objc func toggleTranscriptPanel(_ sender: Any?) {
        if isTranscriptPanelVisible {
            closeTranscriptPanel()
        } else {
            showTranscriptPanel(timelineID: nil)
        }
    }

    func showTranscriptPanel(timelineID: UUID? = nil) {
        let panel: TranscriptPanel
        if let existing = transcriptPanel {
            panel = existing
        } else {
            let created = TranscriptPanel()
            created.onSelectEntry = { [weak self] entry in
                self?.focusTranscriptEntry(entry)
            }
            transcriptPanel = created
            panel = created
        }
        syncTranscriptPanelIfVisible(selectedTimelineID: timelineID, force: true)
        panel.orderFront(nil)
    }

    func closeTranscriptPanel() {
        transcriptPanel?.close()
    }

    private func focusTranscriptEntry(_ entry: TranscriptPanelEntry) {
        guard let clip = item(with: entry.clipID) else { return }
        if miniPlayer.isPlaying || playbackTask != nil {
            stopPlayback()
        }
        selection = [clip.id]
        let localTime = max(0, min(clip.duration, entry.sourceStart - clip.sourceStart))
        playhead = (itemID: clip.id, time: localTime)
        noAnimation {
            updateOverlay()
            updatePlayheadLines()
        }
        refreshActiveSubtitle(item: clip, localTime: localTime)

        if !miniPlayer.isPlaying, playbackTask == nil,
           clip.kind == .video || ownerTimeline(of: clip) != nil || component(of: clip).contains(where: { $0.kind == .video }) {
            scrubOrWarmSequence(clip: clip, at: localTime)
        }

        let screenRect = toScreen(clip.frame)
        if !bounds.insetBy(dx: 40, dy: 40).intersects(screenRect) {
            animateCamera(
                toScale: max(scale, 0.5),
                center: CGPoint(x: clip.frame.midX, y: clip.frame.midY),
                duration: 0.3
            )
        }
    }

    func syncTranscriptPanelIfVisible(selectedTimelineID: UUID? = nil, force: Bool = false) {
        guard force || isTranscriptPanelVisible || selectedTimelineID != nil,
              let panel = transcriptPanel else { return }

        let blocks = items.filter(\.isTimeline).sorted {
            if abs($0.frame.minY - $1.frame.minY) > 1 { return $0.frame.minY < $1.frame.minY }
            return $0.frame.minX < $1.frame.minX
        }

        var timelineModels: [TranscriptPanelTimeline] = []
        for block in blocks {
            let x0 = block.frame.maxX
            let attached = attachedClips(to: block)
            let maxX = attached.map(\.frame.maxX).max() ?? x0
            let tlDuration = max(0, Double((maxX - x0) / Timeline.secondWidth))

            let sortedClips = attached
                .filter { $0.state == .ready && !$0.subtitles.isEmpty && $0.audioGainDB > SubtitleResolver.muteThresholdDB }
                .sorted { a, b in
                    let sa = Double((a.frame.minX - x0) / Timeline.secondWidth)
                    let sb = Double((b.frame.minX - x0) / Timeline.secondWidth)
                    if abs(sa - sb) > 0.001 { return sa < sb }
                    return inferLayer(of: a, on: block) < inferLayer(of: b, on: block)
                }

            var entries: [TranscriptPanelEntry] = []
            for clip in sortedClips {
                let clipTlStart = Double((clip.frame.minX - x0) / Timeline.secondWidth)
                let activeStart = clip.sourceStart
                let activeEnd = clip.sourceStart + clip.duration
                let layer = inferLayer(of: clip, on: block)
                let activeMarkers = clip.markers.filter {
                    $0.time >= activeStart - 0.005 && $0.time <= activeEnd + 0.005
                }

                let activeSegments = clip.subtitles.filter {
                    $0.end > activeStart + 0.001 && $0.start < activeEnd - 0.001
                }
                for (idx, seg) in activeSegments.enumerated() {
                    let text = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }
                    let clampedSrcStart = max(activeStart, seg.start)
                    let clampedSrcEnd = min(activeEnd, seg.end)
                    let tlStart = max(0, clipTlStart + (clampedSrcStart - activeStart))
                    let tlEnd = max(tlStart, clipTlStart + (clampedSrcEnd - activeStart))
                    let markerLabels = activeMarkers
                        .filter { $0.time >= clampedSrcStart - 0.25 && $0.time <= clampedSrcEnd + 0.25 }
                        .map(\.label)
                    entries.append(TranscriptPanelEntry(
                        id: "\(clip.id.uuidString)_\(Int(clampedSrcStart * 1000))_\(idx)",
                        clipID: clip.id,
                        clipName: clip.name,
                        layer: layer,
                        timelineStart: tlStart,
                        timelineEnd: tlEnd,
                        sourceStart: clampedSrcStart,
                        sourceEnd: clampedSrcEnd,
                        text: text,
                        markerLabels: markerLabels
                    ))
                }
            }

            entries.sort {
                if abs($0.timelineStart - $1.timelineStart) > 0.001 { return $0.timelineStart < $1.timelineStart }
                return $0.layer < $1.layer
            }

            timelineModels.append(TranscriptPanelTimeline(
                id: block.id,
                name: block.name,
                duration: tlDuration,
                entries: entries
            ))
        }

        let activeClipID = playhead?.itemID ?? (selection.count == 1 ? selection.first : nil)
        panel.update(
            timelines: timelineModels,
            selectedTimelineID: selectedTimelineID,
            activeClipID: activeClipID
        )
    }

    // MARK: - Timeline block & export

    /// Clips attached to the right side of the block using the Corridor Fixpoint Algorithm.
    /// Captures clips across horizontal gaps and stacked layers (+1/+2 above, -1/-2 below)
    /// while respecting boundaries of other Timeline blocks.
    func attachedClips(to block: CanvasItem) -> [CanvasItem] {
        guard block.isTimeline else { return [] }
        let x0 = block.frame.maxX
        let baseY = block.timelineBaseY
        var bandTop = min(baseY, block.trackEnvelopeTop)
        var bandBottom = max(baseY + Timeline.defaultClipHeight * 1.5, block.trackEnvelopeBottom)

        let otherBlocks = items.filter { $0 !== block && $0.isTimeline }
        func blockVerticalRange(_ b: CanvasItem) -> (top: CGFloat, bottom: CGFloat) {
            (min(b.timelineBaseY, b.frame.minY), max(b.timelineBaseY + Timeline.defaultClipHeight * 1.5, b.frame.maxY))
        }
        func computeMaxXBound(top: CGFloat, bottom: CGFloat) -> CGFloat {
            var bound = CGFloat.greatestFiniteMagnitude
            for other in otherBlocks where other.frame.minX > x0 + 0.5 {
                let r = blockVerticalRange(other)
                if r.top <= bottom + 0.5 && r.bottom >= top - 0.5 {
                    bound = min(bound, other.frame.minX)
                }
            }
            return bound
        }
        func hasInterveningTimeline(before clip: CanvasItem) -> Bool {
            for other in otherBlocks where other.frame.minX > x0 + 0.5 && other.frame.minX <= clip.frame.minX + 0.5 {
                let r = blockVerticalRange(other)
                if r.top <= clip.frame.maxY + 0.5 && r.bottom >= clip.frame.minY - 0.5 {
                    return true
                }
            }
            return false
        }

        var maxXBound = computeMaxXBound(top: bandTop, bottom: bandBottom)
        let candidates = items.filter { !$0.isTimeline && $0.state == .ready && $0.duration > 0 }
        var matchedIDs: Set<UUID> = []
        var result: [CanvasItem] = []

        var changed = true
        while changed {
            changed = false
            for clip in candidates where !matchedIDs.contains(clip.id) {
                let f = clip.frame
                let horizOK = f.maxX > x0 + 0.01
                    && f.minX < maxXBound - 0.5
                    && (f.minX >= x0 - 0.5 || (f.minX < x0 && f.maxX > x0 + 0.01))
                guard horizOK else { continue }
                guard !hasInterveningTimeline(before: clip) else { continue }
                let vertOK = f.minY <= bandBottom + 0.5 && f.maxY >= bandTop - 0.5
                guard vertOK else { continue }

                let group = [clip] + component(of: clip).filter {
                    !$0.isTimeline && $0.state == .ready && $0.duration > 0
                        && $0.frame.maxX > x0 + 0.01
                        && $0.frame.minX < maxXBound - 0.5
                        && !hasInterveningTimeline(before: $0)
                }
                var bandGrew = false
                for c in group where matchedIDs.insert(c.id).inserted {
                    result.append(c)
                    changed = true
                    if c.frame.minY < bandTop {
                        bandTop = c.frame.minY
                        bandGrew = true
                    }
                    if c.frame.maxY > bandBottom {
                        bandBottom = c.frame.maxY
                        bandGrew = true
                    }
                }
                if bandGrew {
                    maxXBound = computeMaxXBound(top: bandTop, bottom: bandBottom)
                }
            }
        }

        return result.sorted {
            if abs($0.frame.minX - $1.frame.minX) > 0.0001 { return $0.frame.minX < $1.frame.minX }
            if abs($0.frame.minY - $1.frame.minY) > 0.0001 { return $0.frame.minY < $1.frame.minY }
            return $0.id.uuidString < $1.id.uuidString
        }
    }

    /// Returns the Timeline block whose attached clips include `item`, if any.
    func ownerTimeline(of item: CanvasItem) -> CanvasItem? {
        guard !item.isTimeline else { return nil }
        return items.first { block in
            block.isTimeline && attachedClips(to: block).contains(where: { $0 === item })
        }
    }

    /// Initial timeline vertical metadata captured at drag start to avoid floating-point drift.
    private func moveTimelineBases(for origins: [UUID: CGPoint]) -> [UUID: (baseY: CGFloat, envTop: CGFloat, envBottom: CGFloat)] {
        var result: [UUID: (baseY: CGFloat, envTop: CGFloat, envBottom: CGFloat)] = [:]
        for item in items where item.isTimeline && origins[item.id] != nil {
            result[item.id] = (item.timelineBaseY, item.trackEnvelopeTop, item.trackEnvelopeBottom)
        }
        return result
    }

    /// Items moved during a drag: selection, plus attached track for any Timeline block.
    private func moveOrigins() -> [UUID: CGPoint] {
        var ids = selection
        for item in items where item.isTimeline && selection.contains(item.id) {
            ids.formUnion(attachedClips(to: item).map(\.id))
        }
        return Dictionary(uniqueKeysWithValues: items.filter { ids.contains($0.id) }.map { ($0.id, $0.frame.origin) })
    }

    func targetBlock(_ sender: Any?) -> CanvasItem? {
        if let item = (sender as? NSMenuItem)?.representedObject as? CanvasItem, item.isTimeline { return item }
        if let sel = items.first(where: { $0.isTimeline && selection.contains($0.id) }) { return sel }
        let blocks = items.filter(\.isTimeline)
        return blocks.count == 1 ? blocks[0] : nil
    }

    @objc func addTimeline(_ sender: Any?) {
        let p = ((sender as? NSMenuItem)?.representedObject as? NSValue)?.pointValue ?? toWorld(viewCenter)
        let size = CanvasItem.timelineSize
        recordUndo(snapshot(), name: "Add Timeline")
        let block = CanvasItem(timelineAt: Timeline.snap(CGPoint(x: p.x - size.width / 2, y: p.y - size.height / 2)))
        registry[block.id] = block
        items.append(block)
        noAnimation { worldLayer.addSublayer(block.layer) }
        selection = [block.id]
        noAnimation { updateOverlay() }
    }

    /// Export the track attached to the block: time 0 is the block's right edge.
    @objc func exportTimeline(_ sender: Any?) {
        guard let window, let block = targetBlock(sender) else { NSSound.beep(); return }
        let x0 = block.frame.maxX
        let sw = Timeline.secondWidth
        let clips = attachedClips(to: block).filter { $0.frame.maxX > x0 + 0.01 }
        guard !clips.isEmpty else {
            TimelineExporter.fail("No video attached to this Timeline block. Snap a clip to its right edge.", in: window)
            return
        }
        stopPlayback()
        let layers = clips.map {
            SequenceBuilder.Layer(item: $0, start: Double(($0.frame.minX - x0) / sw), order: $0.frame.minY)
        }
        TimelineExporter.run(layers: layers, fps: ProjectSettings.shared.frameRate.fps, name: block.name, in: window)
    }

    func buildFCPXMLClips(for block: CanvasItem) -> [FCPXMLExporter.ExportClip] {
        let x0 = block.frame.maxX
        let sw = Timeline.secondWidth
        let clips = attachedClips(to: block).filter { $0.frame.maxX > x0 + 0.01 }
        return clips.map { clip in
            FCPXMLExporter.ExportClip(
                id: clip.id,
                url: clip.url,
                name: clip.name,
                kind: clip.kind,
                timelineStart: Double((clip.frame.minX - x0) / sw),
                sourceStart: clip.sourceStart,
                duration: clip.duration,
                fileDuration: clip.fileDuration,
                layer: inferLayer(of: clip, on: block),
                audioGainDB: clip.audioGainDB,
                isMutedVideo: clip.kind == .video && clip.hasNativeAudio && clip.audibleRange == nil,
                hasNativeAudio: clip.hasNativeAudio,
                markers: clip.markers
            )
        }
    }

    /// Export the track attached to the block as FCPXML v1.10.
    @objc func exportFCPXML(_ sender: Any?) {
        guard let window, let block = targetBlock(sender) else { NSSound.beep(); return }
        let exportClips = buildFCPXMLClips(for: block)
        guard !exportClips.isEmpty else {
            TimelineExporter.fail("No clips attached to this Timeline block. Snap a clip to its right edge.", in: window)
            return
        }
        FCPXMLExporter.run(
            timelineName: block.name,
            clips: exportClips,
            frameRate: ProjectSettings.shared.frameRate,
            in: window
        )
    }

    // MARK: - Default block, rename, jump

    /// An empty canvas starts with one Timeline block whose right edge is at the origin,
    /// so video dropped in the center snaps neatly to its right side.
    private func addDefaultTimeline() {
        let size = CanvasItem.timelineSize
        let block = CanvasItem(timelineAt: CGPoint(x: -size.width, y: -size.height / 2))
        registry[block.id] = block
        items.append(block)
        noAnimation { worldLayer.addSublayer(block.layer) }
    }

    private var renameField: NSTextField?
    var renamingBlock: CanvasItem?

    @objc func renameTimeline(_ sender: Any?) {
        guard let block = targetBlock(sender) else { NSSound.beep(); return }
        beginRename(block)
    }

    /// Inline text field over the block label. Enter or click outside saves, Esc cancels.
    private func beginRename(_ block: CanvasItem) {
        endRename(commit: true)
        let field = NSTextField(string: block.name)
        field.isBordered = false
        field.drawsBackground = true
        field.backgroundColor = .black
        field.textColor = .white
        field.font = .systemFont(ofSize: 13, weight: .semibold)
        field.alignment = .center
        field.focusRingType = .none
        field.delegate = self
        field.wantsLayer = true
        field.layer?.zPosition = 100 // above canvas layers
        addSubview(field)
        renameField = field
        renamingBlock = block
        positionRenameField()
        noAnimation { labels[block.id]?.isHidden = true }
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    private func positionRenameField() {
        guard let field = renameField, let block = renamingBlock else { return }
        let r = toScreen(block.frame)
        field.frame = CGRect(x: r.minX + 6, y: r.midY - 11, width: max(r.width - 12, 80), height: 22)
    }

    func endRename(commit: Bool) {
        guard let field = renameField, let block = renamingBlock else { return }
        renameField = nil
        renamingBlock = nil
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        field.removeFromSuperview()
        if commit, !text.isEmpty, text != block.name {
            recordUndo(snapshot(), name: "Rename Timeline")
            block.title = text
        }
        window?.makeFirstResponder(self)
        noAnimation { updateOverlay() }
    }

    /// Last block jumped to via T — next press picks the next one in creation order.
    private var lastJumpBlockID: UUID?

    /// T: frame a Timeline block together with its track. Cycles when there are multiple.
    private func jumpToNextTimeline() {
        let blocks = items.filter(\.isTimeline)
        guard !blocks.isEmpty else { NSSound.beep(); return }
        var index = 0
        if let last = lastJumpBlockID, let i = blocks.firstIndex(where: { $0.id == last }) {
            index = (i + 1) % blocks.count
        }
        let block = blocks[index]
        lastJumpBlockID = block.id

        let frames = [block.frame] + attachedClips(to: block).map(\.frame)
        let union = frames.dropFirst().reduce(frames[0]) { $0.union($1) }
        let pad: CGFloat = 100
        let avail = CGSize(width: max(bounds.width - pad * 2, 50), height: max(bounds.height - pad * 2, 50))
        // Fit block and track, but no closer than 100%.
        let s = min(max(min(avail.width / union.width, avail.height / union.height), minScale), 1)
        animateCamera(toScale: s, center: CGPoint(x: union.midX, y: union.midY))
    }

    private var cameraAnimation: Timer?

    private func stopCameraAnimation() {
        cameraAnimation?.invalidate()
        cameraAnimation = nil
    }

    /// Smooth camera fly-to: scale interpolates logarithmically, center linearly in world space.
    func animateCamera(toScale s1: CGFloat, center c1: CGPoint, duration: Double = 0.4) {
        stopCameraAnimation()
        let s0 = scale
        let c0 = toWorld(viewCenter)
        let start = CACurrentMediaTime()
        cameraAnimation = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                let p = min(1, (CACurrentMediaTime() - start) / duration)
                let e = CGFloat(p < 0.5 ? 2 * p * p : 1 - pow(-2 * p + 2, 2) / 2)
                let sc = exp(log(s0) + (log(s1) - log(s0)) * e)
                let c = CGPoint(x: c0.x + (c1.x - c0.x) * e, y: c0.y + (c1.y - c0.y) * e)
                self.scale = sc
                self.offset = CGPoint(x: self.viewCenter.x - c.x * sc, y: self.viewCenter.y - c.y * sc)
                if p >= 1 { timer.invalidate(); self.cameraAnimation = nil }
                self.applyCamera(scaleChanged: true, interactiveMotion: p < 1)
            }
        }
    }

    // MARK: - Audio: detach / merge

    /// Detach a video's audio into a separate audio clip directly below it (flush — stays
    /// in the same stack and plays during playback and export).
    @objc func detachAudio(_ sender: Any?) {
        guard let video = targetItem(sender), video.kind == .video,
              let link = video.audio, let range = video.audibleRange else { NSSound.beep(); return }
        recordUndo(snapshot(), name: "Detach Audio")
        let length = range.upperBound - range.lowerBound
        // Layout does not change: video stays in place, audio strip becomes
        // a separate clip in the same spot. Only corners change (each gets its own 4).
        let strip = video.audioStripHeight
        video.audio = nil
        video.frame.size.height -= strip
        video.relayout()
        let frame = CGRect(x: video.frame.minX + Timeline.width(forSeconds: range.lowerBound), y: video.frame.maxY,
                           width: Timeline.width(forSeconds: length), height: strip)
        let clip = CanvasItem(audioFrom: link, sourceStart: link.zero + range.lowerBound, duration: length, frame: frame)
        miniPlayer.detach(itemID: video.id)
        stopPlayback()

        registry[clip.id] = clip
        if let i = items.firstIndex(where: { $0 === video }) { items.insert(clip, at: i + 1) } else { items.append(clip) }
        noAnimation {
            if video.layer.superlayer === worldLayer {
                worldLayer.insertSublayer(clip.layer, above: video.layer)
            }
        }
        for i in groups.indices where groups[i].members.contains(video.id) { groups[i].members.insert(clip.id) }
        selection = [clip.id]
        noAnimation { updateOverlay() }
        updateFilmstrips()
    }

    /// True when exactly one muted/audio-less video and one audio clip are selected.
    private func mergePair() -> (video: CanvasItem, audio: CanvasItem)? {
        let picked = items.filter { selection.contains($0.id) && $0.state == .ready }
        guard picked.count == 2,
              let video = picked.first(where: { $0.kind == .video }),
              let audio = picked.first(where: { $0.kind == .audio }),
              video.audibleRange == nil else { return nil }
        return (video, audio)
    }

    /// Attach an audio clip to a video: keeps its time position if it overlaps the video,
    /// otherwise aligns to the start of the video. The audio clip leaves the canvas and becomes the video's audio.
    @objc func mergeAudio(_ sender: Any?) {
        guard let (video, audio) = mergePair(), let source = audio.audio else { NSSound.beep(); return }
        recordUndo(snapshot(), name: "Merge Video and Audio")
        let overlaps = audio.frame.maxX > video.frame.minX && audio.frame.minX < video.frame.maxX
        let startInVideo = overlaps ? Double((audio.frame.minX - video.frame.minX) / Timeline.secondWidth) : 0
        video.audio = LinkedAudio(asset: source.asset, url: source.url, zero: audio.sourceStart - startInVideo,
                                  rangeStart: audio.sourceStart, rangeEnd: audio.sourceStart + audio.duration)
        // Audio strip is added beneath the picture: clip is 1.5x taller, picture keeps the same size.
        video.frame.size.height = (video.frame.height * 1.5).rounded()
        video.relayout()
        miniPlayer.detach(itemID: video.id)
        miniPlayer.detach(itemID: audio.id)
        stopPlayback()

        audio.cancelFilmstrip()
        audio.layer.removeFromSuperlayer()
        labels.removeValue(forKey: audio.id)?.removeFromSuperlayer()
        items.removeAll { $0 === audio }
        for i in groups.indices { groups[i].members.remove(audio.id) }
        groups.removeAll { $0.members.isEmpty }
        dropStaleEditing()
        if playhead?.itemID == audio.id { playhead = nil }
        selection = [video.id]
        hoveredID = nil
        noAnimation { updateOverlay() }
        updateHover()
    }

    // MARK: - Undo / Redo

    func snapshot() -> Snapshot {
        Snapshot(items: items.map {
            ItemState(
                id: $0.id,
                frame: $0.frame,
                sourceStart: $0.sourceStart,
                duration: $0.duration,
                ready: $0.state == .ready,
                title: $0.isTimeline ? $0.title : "",
                audio: $0.audio,
                audioGainDB: $0.audioGainDB,
                audioFadeInSeconds: $0.audioFadeInSeconds,
                audioFadeOutSeconds: $0.audioFadeOutSeconds,
                subtitles: $0.subtitles,
                markers: $0.markers,
                note: $0.note,
                timelineBaseY: $0.isTimeline ? $0.timelineBaseY : 0,
                trackEnvelopeTop: $0.isTimeline ? $0.trackEnvelopeTop : 0,
                trackEnvelopeBottom: $0.isTimeline ? $0.trackEnvelopeBottom : 0,
                trackLayer: $0.isTimeline ? nil : $0.trackLayer
            )
        }, groups: groups, groupCounter: groupCounter)
    }

    /// Record state `before` as an undo step named `name`.
    func recordUndo(_ before: Snapshot, name: String) {
        if suppressUndoDepth > 0 { return }
        if activeTransaction != nil {
            activeTransaction?.opCount += 1
            return
        }
        pushUndoSnapshot(before, name: name)
    }

    func pushUndoSnapshot(_ before: Snapshot, name: String) {
        guard let um = window?.undoManager else { return }
        if !um.isUndoing && !um.isRedoing && um.groupingLevel == 0 {
            let prevGroupsByEvent = um.groupsByEvent
            um.groupsByEvent = false
            um.beginUndoGrouping()
            um.registerUndo(withTarget: self) { target in
                MainActor.assumeIsolated { target.restore(before, name: name) }
            }
            um.setActionName(name)
            um.endUndoGrouping()
            um.groupsByEvent = prevGroupsByEvent
        } else {
            um.registerUndo(withTarget: self) { target in
                MainActor.assumeIsolated { target.restore(before, name: name) }
            }
            um.setActionName(name)
        }
        window?.isDocumentEdited = true
    }

    func resetTransactionTimeout() {
        guard var tx = activeTransaction else { return }
        tx.timeoutTask?.cancel()
        let txID = tx.id
        let timeout = tx.timeoutSeconds
        tx.timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard let self, !Task.isCancelled,
                  let current = self.activeTransaction, current.id == txID else { return }
            if !self.activeMCPTools.isEmpty {
                self.resetTransactionTimeout()
                return
            }
            self.activeTransaction = nil
            self.lastAIStatusText = nil
            self.aiBadgeHideTask?.cancel()
            self.aiBadgeHideTask = nil
            self.applySnapshot(current.initialSnapshot)
        }
        activeTransaction = tx
    }

    private func beginUndoableDrag(_ name: String) {
        dragSnapshot = (snapshot(), name)
    }

    /// Pure state restoration without touching `UndoManager`.
    func applySnapshot(_ snap: Snapshot) {
        stopPlayback()
        warmSequenceTask?.cancel()
        warmSequenceTask = nil
        cachedSequence = nil
        miniPlayer.detachAll()

        let keep = Set(snap.items.map(\.id))
        for item in items where !keep.contains(item.id) {
            item.cancelFilmstrip()
            item.layer.removeFromSuperlayer()
            labels.removeValue(forKey: item.id)?.removeFromSuperlayer()
        }
        items = snap.items.compactMap { st in
            guard let item = registry[st.id] else { return nil }
            if st.ready, item.state == .ready {
                item.audio = st.audio
                item.audioGainDB = st.audioGainDB
                item.audioFadeInSeconds = st.audioFadeInSeconds
                item.audioFadeOutSeconds = st.audioFadeOutSeconds
                item.subtitles = st.subtitles
                item.markers = st.markers
                item.note = st.note
                item.trackLayer = st.trackLayer
                item.restore(sourceStart: st.sourceStart, duration: st.duration, frame: st.frame)
            } else {
                if item.isTimeline {
                    item.frame = st.frame
                    item.title = st.title
                    item.timelineBaseY = st.timelineBaseY
                    item.trackEnvelopeTop = st.trackEnvelopeTop
                    item.trackEnvelopeBottom = st.trackEnvelopeBottom
                } else {
                    item.frame.origin = st.frame.origin
                    item.audioGainDB = st.audioGainDB
                    item.audioFadeInSeconds = st.audioFadeInSeconds
                    item.audioFadeOutSeconds = st.audioFadeOutSeconds
                    item.subtitles = st.subtitles
                    item.markers = st.markers
                    item.note = st.note
                    item.trackLayer = st.trackLayer
                }
            }
            return item
        }
        noAnimation {
            worldLayer.sublayers?.forEach { $0.removeFromSuperlayer() }
        }
        attachedWorldLayerIDs.removeAll()
        groups = snap.groups
        groupCounter = snap.groupCounter

        selection.formIntersection(keep)
        if let ph = playhead, !keep.contains(ph.itemID) { playhead = nil }
        dropStaleEditing()
        hoveredID = nil
        refreshActiveSubtitle()
        noAnimation { updateOverlay() }
        updateFilmstrips()
        updateHover()
    }

    /// Apply a snapshot. Current state is registered as the inverse step —
    /// so undo becomes redo and vice versa.
    func restore(_ snap: Snapshot, name: String) {
        pushUndoSnapshot(snapshot(), name: name)
        applySnapshot(snap)
    }

    @objc func undo(_ sender: Any?) { window?.undoManager?.undo() }
    @objc func redo(_ sender: Any?) { window?.undoManager?.redo() }

    /// Not while dragging or during an active MCP transaction — otherwise undo would corrupt an in-progress action.
    var isIdle: Bool {
        guard activeTransaction == nil else { return false }
        if case .none = drag { return true } else { return false }
    }

    // MARK: - Groups

    /// Expand a clip set to include all members of their groups.
    private func expandToGroups(_ ids: Set<UUID>) -> Set<UUID> {
        var result = ids
        for g in groups where !g.members.isDisjoint(with: ids) { result.formUnion(g.members) }
        return result
    }

    private func groupScreenRect(_ g: CanvasGroup) -> CGRect? {
        let frames = items.filter { g.members.contains($0.id) }.map(\.frame)
        guard let first = frames.first else { return nil }
        let union = frames.dropFirst().reduce(first) { $0.union($1) }
        return toScreen(union).insetBy(dx: -groupPadding, dy: -groupPadding)
    }

    private func groupOf(_ itemID: UUID) -> CanvasGroup? {
        groups.first { $0.members.contains(itemID) }
    }

    /// Clip inside a closed group: edited only together with the group.
    private func isLocked(_ item: CanvasItem) -> Bool {
        guard let g = groupOf(item.id) else { return false }
        return g.id != editingGroupID
    }

    /// What clicking a clip selects: the clip itself or its entire closed group.
    private func selectionUnit(for item: CanvasItem) -> Set<UUID> {
        isLocked(item) ? expandToGroups([item.id]) : [item.id]
    }

    private func enterGroup(_ g: CanvasGroup, selecting item: CanvasItem?) {
        editingGroupID = g.id
        selection = item.map { [$0.id] } ?? []
        noAnimation { updateOverlay() }
    }

    private func exitGroupEditing() {
        guard editingGroupID != nil else { return }
        editingGroupID = nil
        noAnimation { updateOverlay() }
    }

    /// Open group disappeared (ungrouped / clips deleted) — exit group editing.
    func dropStaleEditing() {
        if let id = editingGroupID, !groups.contains(where: { $0.id == id }) { editingGroupID = nil }
    }

    @objc func editGroup(_ sender: Any?) {
        guard let item = (sender as? NSMenuItem)?.representedObject as? CanvasItem,
              let g = groupOf(item.id) else { return }
        enterGroup(g, selecting: item)
    }

    @objc func groupSelection(_ sender: Any?) {
        // Timeline blocks cannot be grouped.
        let selection = Set(selection.filter { item(with: $0)?.isTimeline == false })
        guard !selection.isEmpty else { NSSound.beep(); return }
        recordUndo(snapshot(), name: "Group")
        // No nested groups yet: clips move out of old groups into the new one.
        for i in groups.indices { groups[i].members.subtract(selection) }
        groups.removeAll { $0.members.isEmpty }
        groupCounter += 1
        groups.append(CanvasGroup(name: "Group \(groupCounter)", members: selection))
        editingGroupID = nil
        noAnimation { updateOverlay() }
    }

    @objc func ungroupSelection(_ sender: Any?) {
        let undoState = snapshot()
        let before = groups.count
        groups.removeAll { !$0.members.isDisjoint(with: selection) }
        if groups.count == before { NSSound.beep() } else { recordUndo(undoState, name: "Ungroup") }
        dropStaleEditing()
        noAnimation { updateOverlay() }
    }

    // MARK: Group header (colored bar with title above the ruler)

    private final class GroupHeader {
        let layer = CALayer()
        let text = CATextLayer()
    }

    /// Group colors: (name, fill, text color).
    static let groupPalette: [(name: String, color: NSColor, text: NSColor)] = [
        ("Gray", NSColor(calibratedWhite: 0.36, alpha: 1), .white),
        ("Red", NSColor(calibratedRed: 0.80, green: 0.28, blue: 0.27, alpha: 1), .white),
        ("Orange", NSColor(calibratedRed: 0.88, green: 0.52, blue: 0.20, alpha: 1), .white),
        ("Yellow", NSColor(calibratedRed: 0.90, green: 0.76, blue: 0.22, alpha: 1), NSColor(calibratedWhite: 0.1, alpha: 1)),
        ("Green", NSColor(calibratedRed: 0.30, green: 0.62, blue: 0.38, alpha: 1), .white),
        ("Teal", NSColor(calibratedRed: 0.20, green: 0.60, blue: 0.62, alpha: 1), .white),
        ("Blue", NSColor(calibratedRed: 0.25, green: 0.50, blue: 0.85, alpha: 1), .white),
        ("Purple", NSColor(calibratedRed: 0.55, green: 0.38, blue: 0.80, alpha: 1), .white),
        ("Pink", NSColor(calibratedRed: 0.80, green: 0.38, blue: 0.60, alpha: 1), .white),
    ]

    static func groupColorIndex(for nameOrIndex: Any?) -> Int? {
        guard let raw = nameOrIndex else { return nil }
        if let name = raw as? String {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return groupPalette.firstIndex { $0.name.lowercased() == trimmed }
        }
        if let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
            let d = n.doubleValue
            if d.isFinite && d.rounded() == d {
                let idx = Int(d)
                if idx >= 0 && idx < groupPalette.count { return idx }
            }
        }
        if let idx = raw as? Int, idx >= 0 && idx < groupPalette.count {
            return idx
        }
        return nil
    }

    static func colorEntry(for name: String) -> (name: String, color: NSColor, text: NSColor) {
        if let idx = groupColorIndex(for: name) {
            return groupPalette[idx]
        }
        return groupPalette[3]
    }

    private static func swatch(_ color: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
            color.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
    }

    /// Header placement: directly above the clips, spanning the full width of the group (first clip to last).
    /// Hover ruler is drawn even higher — above the header.
    private func groupHeaderRect(_ g: CanvasGroup) -> CGRect? {
        let frames = items.filter { g.members.contains($0.id) }.map(\.frame)
        guard let first = frames.first else { return nil }
        let r = toScreen(frames.dropFirst().reduce(first) { $0.union($1) })
        return CGRect(x: r.minX, y: r.minY - groupHeaderGap - groupHeaderHeight,
                      width: r.width, height: groupHeaderHeight)
    }

    private func groupHeaderHit(screen p: CGPoint) -> CanvasGroup? {
        groups.last { groupHeaderRect($0)?.contains(p) == true }
    }

    /// Empty space inside an open group (invisible area around its clips) —
    /// dragging here draws a selection marquee over the group's clips.
    private func editingAreaHit(screen p: CGPoint) -> CanvasGroup? {
        guard let id = editingGroupID, let g = groups.first(where: { $0.id == id }),
              groupScreenRect(g)?.contains(p) == true else { return nil }
        return g
    }

    private func makeGroupHeader(scale s: CGFloat) -> GroupHeader {
        let h = GroupHeader()
        h.layer.cornerRadius = objectCornerRadius
        h.layer.borderColor = NSColor.white.cgColor
        h.layer.actions = ["position": NSNull(), "bounds": NSNull(), "backgroundColor": NSNull(),
                           "borderWidth": NSNull(), "hidden": NSNull()]
        h.text.fontSize = 11
        h.text.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        h.text.truncationMode = .end
        h.text.contentsScale = s
        h.text.actions = ["position": NSNull(), "bounds": NSNull(), "contents": NSNull(),
                          "hidden": NSNull(), "foregroundColor": NSNull()]
        h.layer.addSublayer(h.text)
        overlayLayer.insertSublayer(h.layer, below: hoverOutline)
        return h
    }

    private func updateGroupHeaders(scale s: CGFloat) {
        if groups.isEmpty && groupHeaders.isEmpty {
            editingOutline.path = nil
            return
        }
        let visibleBounds = bounds.insetBy(dx: -40, dy: -40)
        var itemsByID: [UUID: CanvasItem] = [:]
        itemsByID.reserveCapacity(items.count)
        for item in items { itemsByID[item.id] = item }

        var alive = Set<UUID>()
        let editing = CGMutablePath()
        for g in groups {
            var unionWorld: CGRect?
            for memberID in g.members {
                guard let frame = itemsByID[memberID]?.frame else { continue }
                unionWorld = unionWorld.map { $0.union(frame) } ?? frame
            }
            guard let unionWorld else { continue }
            alive.insert(g.id)

            let screenUnion = toScreen(unionWorld)
            let r = CGRect(x: screenUnion.minX, y: screenUnion.minY - groupHeaderGap - groupHeaderHeight,
                           width: screenUnion.width, height: groupHeaderHeight)
            let isEditing = g.id == editingGroupID
            if isEditing {
                let box = screenUnion.insetBy(dx: -groupPadding, dy: -groupPadding)
                if box.intersects(visibleBounds) {
                    editing.addRoundedRect(in: box, cornerWidth: objectCornerRadius, cornerHeight: objectCornerRadius)
                }
            }

            guard r.intersects(visibleBounds) else {
                if let existing = groupHeaders[g.id], !existing.layer.isHidden {
                    existing.layer.isHidden = true
                }
                continue
            }

            let isSelected = isEditing || g.members.isSubset(of: selection)
            let header = groupHeaders[g.id] ?? { let h = makeGroupHeader(scale: s); groupHeaders[g.id] = h; return h }()
            let style = Self.groupPalette[min(g.colorIndex, Self.groupPalette.count - 1)]

            header.layer.isHidden = false
            header.layer.frame = r
            header.layer.backgroundColor = style.color.cgColor
            header.layer.borderWidth = isSelected ? 1.5 : 0
            header.text.contentsScale = s
            let textString: String
            if let note = g.note, !note.isEmpty {
                textString = isEditing ? "\(g.name) · editing (Esc to exit)" : "\(g.name) — \(note)"
            } else {
                textString = isEditing ? "\(g.name) · editing (Esc to exit)" : g.name
            }
            if (header.text.string as? String) != textString {
                header.text.string = textString
            }
            header.text.foregroundColor = style.text.cgColor
            header.text.frame = CGRect(x: 8, y: (r.height - 14) / 2, width: max(r.width - 16, 0), height: 14)
            header.text.isHidden = r.width < 40
        }
        for (id, header) in groupHeaders where !alive.contains(id) {
            header.layer.removeFromSuperlayer()
            groupHeaders.removeValue(forKey: id)
        }
        editingOutline.path = editing
    }

    @objc func setGroupColor(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID,
              let i = groups.firstIndex(where: { $0.id == id }), groups[i].colorIndex != sender.tag else { return }
        recordUndo(snapshot(), name: "Group Color")
        groups[i].colorIndex = sender.tag
        noAnimation { updateOverlay() }
    }

    // MARK: - Context menu

    override func menu(for event: NSEvent) -> NSMenu? {
        let p = location(event)
        let w = toWorld(p)
        let menu = NSMenu()
        menu.autoenablesItems = true
        func add(_ title: String, _ action: Selector, _ object: Any?) {
            let mi = NSMenuItem(title: title, action: action, keyEquivalent: "")
            mi.target = self
            mi.representedObject = object
            menu.addItem(mi)
        }

        miniPlayer.hide()
        if let group = groupHeaderHit(screen: p) {
            // Right-click on group header: color picker and group actions.
            selection = group.members
            noAnimation { updateOverlay() }
            for (i, entry) in Self.groupPalette.enumerated() {
                let mi = NSMenuItem(title: entry.name, action: #selector(setGroupColor(_:)), keyEquivalent: "")
                mi.target = self
                mi.tag = i
                mi.representedObject = group.id
                mi.image = Self.swatch(entry.color)
                mi.state = i == group.colorIndex ? .on : .off
                menu.addItem(mi)
            }
            menu.addItem(.separator())
            add("Edit Group", #selector(editGroup(_:)), group.members.first.flatMap { item(with: $0) })
            add("Ungroup", #selector(ungroupSelection(_:)), nil)
            menu.addItem(.separator())
            add("Delete Group and Clips", #selector(delete(_:)), nil)
        } else if let item = hitTest(world: w), item.isTimeline {
            if let e = editingGroupID, groupOf(item.id)?.id != e { exitGroupEditing() }
            selection = [item.id]
            noAnimation { updateOverlay() }
            add("Export…", #selector(exportTimeline(_:)), item)
            add("Export FCPXML…", #selector(exportFCPXML(_:)), item)
            menu.addItem(.separator())
            add("Transcribe All Clips", #selector(transcribeTimelineClips(_:)), item)
            menu.addItem(.separator())
            add("Rename", #selector(renameTimeline(_:)), item)
            menu.addItem(.separator())
            add("Delete", #selector(delete(_:)), item)
        } else if let item = hitTest(world: w) {
            if let e = editingGroupID, groupOf(item.id)?.id != e { exitGroupEditing() }
            if !selection.contains(item.id) {
                selection = selectionUnit(for: item)
                noAnimation { updateOverlay() }
            }
            if isLocked(item) {
                add("Edit Group", #selector(editGroup(_:)), item)
                menu.addItem(.separator())
            }
            add("Copy", #selector(copy(_:)), item)
            add("Paste After Clip", #selector(paste(_:)), item)
            menu.addItem(.separator())
            add("Get Info", #selector(showClipInfo(_:)), item)
            if item.state == .ready, item.audibleRange != nil || item.isAudio {
                add("Transcribe Clip", #selector(transcribeMenuClip(_:)), item)
            }
            menu.addItem(.separator())
            if item.kind == .video, item.audibleRange != nil {
                add("Detach Audio", #selector(detachAudio(_:)), item)
            }
            if mergePair() != nil {
                add("Merge Video and Audio", #selector(mergeAudio(_:)), nil)
            }
            if (item.kind == .video && item.audibleRange != nil) || mergePair() != nil { menu.addItem(.separator()) }
            add("Group", #selector(groupSelection(_:)), nil)
            if groups.contains(where: { !$0.members.isDisjoint(with: selection) }) {
                add("Ungroup", #selector(ungroupSelection(_:)), nil)
            }
            menu.addItem(.separator())
            add("Delete", #selector(delete(_:)), item)
        } else {
            add("Paste", #selector(paste(_:)), NSValue(point: w))
            add("Add Timeline", #selector(addTimeline(_:)), NSValue(point: w))
            if !selection.isEmpty {
                menu.addItem(.separator())
                add("Group Selection", #selector(groupSelection(_:)), nil)
            }
        }
        return menu
    }

    func finishTranscriptionProgress(on targets: [CanvasItem], succeeded: Bool) {
        guard !targets.isEmpty else { return }
        if succeeded {
            for item in targets {
                item.transcriptionProgress = 1.0
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 250_000_000)
                for item in targets {
                    if let p = item.transcriptionProgress, p >= 0.99 {
                        item.transcriptionProgress = nil
                    }
                }
            }
        } else {
            for item in targets {
                item.transcriptionProgress = nil
            }
        }
    }

    func resolveTranscriptionSource(for clip: CanvasItem) -> (url: URL, start: Double?, duration: Double?, timestampShift: Double)? {
        guard let linked = clip.audio, let range = clip.audibleRange else { return nil }
        let dur = range.upperBound - range.lowerBound
        guard dur > 1e-4 else { return nil }
        let start = linked.zero + range.lowerBound
        let timestampShift = clip.sourceStart - linked.zero
        return (url: linked.url, start: start, duration: dur, timestampShift: timestampShift)
    }

    func shiftTranscriptSegments(_ segments: [TranscriptSegment], by shift: Double) -> [TranscriptSegment] {
        guard abs(shift) > 1e-6 else { return segments }
        func r3(_ v: Double) -> Double { (v * 1000).rounded() / 1000 }
        return segments.map { seg in
            let shiftedWords = seg.words?.map { w in
                TranscriptWord(
                    word: w.word,
                    start: r3(w.start + shift),
                    end: r3(w.end + shift),
                    probability: w.probability
                )
            }
            return TranscriptSegment(
                start: r3(seg.start + shift),
                end: r3(seg.end + shift),
                text: seg.text,
                words: shiftedWords
            )
        }
    }

    @objc func transcribeMenuClip(_ sender: Any?) {
        guard let clip = targetItem(sender), !clip.isTimeline, clip.state == .ready,
              let source = resolveTranscriptionSource(for: clip) else { return }
        let epoch = projectEpoch
        let taskID = UUID()
        clip.transcriptionProgress = 0.05
        let task = Task { @MainActor [weak self] in
            defer { self?.activeUITranscriptionTasks.removeValue(forKey: taskID) }
            guard let self else { return }
            do {
                let out = try await WhisperModelManager.shared.transcribe(
                    url: source.url,
                    start: source.start,
                    duration: source.duration,
                    onProgress: { [weak self, weak weakClip = clip] p in
                        Task { @MainActor in
                            guard let self, self.projectEpoch == epoch else { return }
                            weakClip?.transcriptionProgress = p
                        }
                    }
                )
                guard !Task.isCancelled, self.projectEpoch == epoch, self.item(with: clip.id) != nil else { return }
                let shifted = self.shiftTranscriptSegments(out.segments, by: source.timestampShift)
                let before = self.snapshot()
                self.applySubtitles(shifted, to: clip, matchingURL: nil)
                if before != self.snapshot() {
                    self.recordUndo(before, name: "Transcribe")
                }
                self.finishTranscriptionProgress(on: [clip], succeeded: true)
            } catch {
                guard !Task.isCancelled, self.projectEpoch == epoch else { return }
                self.finishTranscriptionProgress(on: [clip], succeeded: false)
                if let window = self.window {
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = "Failed to Transcribe Clip"
                    alert.informativeText = (error as? MCPError)?.message ?? error.localizedDescription
                    alert.beginSheetModal(for: window, completionHandler: nil)
                }
            }
        }
        activeUITranscriptionTasks[taskID] = task
    }

    @objc func transcribeTimelineClips(_ sender: Any?) {
        guard let block = targetBlock(sender) else { return }
        let clips = attachedClips(to: block)
            .filter { $0.state == .ready && ($0.audibleRange != nil || $0.isAudio) }
            .sorted { ($0.frame.minX, $0.frame.minY) < ($1.frame.minX, $1.frame.minY) }
        guard !clips.isEmpty else { return }

        let epoch = projectEpoch
        let taskID = UUID()
        let task = Task { @MainActor [weak self] in
            defer { self?.activeUITranscriptionTasks.removeValue(forKey: taskID) }
            guard let self else { return }
            let before = self.snapshot()
            block.transcriptionProgress = 0.02
            var anySucceeded = false
            var lastError: Error? = nil

            for (idx, clip) in clips.enumerated() {
                guard !Task.isCancelled, self.projectEpoch == epoch else { return }
                guard self.item(with: clip.id) != nil,
                      let source = self.resolveTranscriptionSource(for: clip) else { continue }
                clip.transcriptionProgress = 0.05
                do {
                    let out = try await WhisperModelManager.shared.transcribe(
                        url: source.url,
                        start: source.start,
                        duration: source.duration,
                        onProgress: { [weak self, weak weakClip = clip, weak weakBlock = block] p in
                            Task { @MainActor in
                                guard let self, self.projectEpoch == epoch else { return }
                                weakClip?.transcriptionProgress = p
                                weakBlock?.transcriptionProgress = max(0.02, min(0.99, (Double(idx) + p) / Double(clips.count)))
                            }
                        }
                    )
                    guard !Task.isCancelled, self.projectEpoch == epoch, self.item(with: clip.id) != nil else { return }
                    let shifted = self.shiftTranscriptSegments(out.segments, by: source.timestampShift)
                    self.applySubtitles(shifted, to: clip, matchingURL: nil)
                    anySucceeded = true
                    self.finishTranscriptionProgress(on: [clip], succeeded: true)
                } catch {
                    guard !Task.isCancelled, self.projectEpoch == epoch else { return }
                    self.finishTranscriptionProgress(on: [clip], succeeded: false)
                    lastError = error
                    let msg = ((error as? MCPError)?.message ?? error.localizedDescription).lowercased()
                    if msg.contains("is not downloaded yet") {
                        break
                    }
                }
            }

            guard !Task.isCancelled, self.projectEpoch == epoch else { return }
            if anySucceeded && before != self.snapshot() {
                self.recordUndo(before, name: "Transcribe Timeline")
            }
            self.finishTranscriptionProgress(on: [block], succeeded: anySucceeded && lastError == nil)

            if let err = lastError, let window = self.window {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "Failed to Transcribe Timeline Clips"
                alert.informativeText = (err as? MCPError)?.message ?? err.localizedDescription
                alert.beginSheetModal(for: window, completionHandler: nil)
            }
        }
        activeUITranscriptionTasks[taskID] = task
    }

    func applySubtitles(_ segments: [TranscriptSegment], to clip: CanvasItem?, matchingURL url: URL?) {
        if let clip {
            clip.subtitles = segments
        } else if let url {
            let stdPath = url.standardizedFileURL.path
            for item in items where !item.isTimeline && item.url.standardizedFileURL.path == stdPath {
                item.subtitles = segments
            }
        }
        refreshActiveSubtitle()
    }

    @objc func delete(_ sender: Any?) {
        guard !selection.isEmpty else { return }
        if let block = renamingBlock, selection.contains(block.id) {
            endRename(commit: false)
        }
        recordUndo(snapshot(), name: "Delete")
        for item in items where selection.contains(item.id) {
            item.cancelFilmstrip()
            item.layer.removeFromSuperlayer()
            labels.removeValue(forKey: item.id)?.removeFromSuperlayer()
            miniPlayer.detach(itemID: item.id)
        }
        if let ph = playhead, selection.contains(ph.itemID) { playhead = nil }
        if playingChain.contains(where: { selection.contains($0.id) }) { stopPlayback() }
        for i in groups.indices { groups[i].members.subtract(selection) }
        groups.removeAll { $0.members.isEmpty }
        dropStaleEditing()
        items.removeAll { selection.contains($0.id) }
        selection.removeAll()
        hoveredID = nil
        noAnimation { updateOverlay() }
        updateHover()
    }

    @objc override func selectAll(_ sender: Any?) {
        selection = Set(items.map(\.id))
        noAnimation { updateOverlay() }
    }

    /// Tear down all canvas content without adding a default timeline block.
    func resetCanvasForProjectLoad() {
        projectEpoch &+= 1
        for task in activeUITranscriptionTasks.values {
            task.cancel()
        }
        activeUITranscriptionTasks.removeAll()

        stopCameraAnimation()
        infoPopover?.close()
        infoPopover = nil
        if isFullscreenPreviewVisible {
            closeFullscreenPreview()
        }
        drag = .none
        dragSnapshot = nil
        endRename(commit: false)

        stopPlayback()
        warmSequenceTask?.cancel()
        warmSequenceTask = nil
        filmstripDebounceTask?.cancel()
        filmstripDebounceTask = nil
        FilmstripScheduler.shared.cancelAll()
        WaveformCache.shared.cancelPending()
        WaveformCache.shared.clearMemoryCache()
        MediaCache.shared.invalidateInMemoryKeys()
        lastVisibleIDs.removeAll()
        attachedWorldLayerIDs.removeAll()
        invalidateTopologyCache()
        cachedAttachedByTimeline.removeAll()
        cachedCornerMasks.removeAll()
        cachedHasClipBelow.removeAll()

        var avGarbage: [AnyObject] = []
        if let seq = cachedSequence {
            avGarbage.append(seq.result.playerItem)
            avGarbage.append(seq.result.asset)
            cachedSequence = nil
        }

        miniPlayer.detachAll()
        previewPanel?.show(name: nil, time: 0, duration: 0)
        fullscreenWindow?.show(name: nil, time: 0, duration: 0)

        var seenItems: Set<ObjectIdentifier> = []
        var uniqueItems: [CanvasItem] = []
        for item in items {
            if seenItems.insert(ObjectIdentifier(item)).inserted {
                uniqueItems.append(item)
            }
        }
        for item in registry.values {
            if seenItems.insert(ObjectIdentifier(item)).inserted {
                uniqueItems.append(item)
            }
        }

        noAnimation {
            for item in uniqueItems {
                avGarbage.append(contentsOf: item.prepareForTeardown())
            }
            worldLayer.sublayers?.forEach { $0.removeFromSuperlayer() }
            for label in labels.values { label.removeFromSuperlayer() }
            for header in groupHeaders.values { header.layer.removeFromSuperlayer() }
            markerOverlayLayer.sublayers?.forEach { $0.removeFromSuperlayer() }
        }
        labels.removeAll()
        groupHeaders.removeAll()
        items.removeAll()
        registry.removeAll()
        groups.removeAll()
        groupCounter = 0
        selection.removeAll()
        editingGroupID = nil
        hoveredID = nil
        hoveredEdge = nil
        playhead = nil
        clearAIHighlights()
        refreshActiveSubtitle(item: nil, localTime: 0)

        // Drop undo snapshots while `avGarbage` still holds strong references to AVURLAssets,
        // then cancel and release all AVFoundation handles off the main thread.
        window?.undoManager?.removeAllActions()
        releaseAVHandlesOffMain(avGarbage)
    }

    @objc func newProject(_ sender: Any?) {
        activeTransaction?.timeoutTask?.cancel()
        activeTransaction = nil
        resetCanvasForProjectLoad()
        currentProjectURL = nil
        window?.undoManager?.removeAllActions()
        window?.title = "Cutboard"
        window?.representedURL = nil
        window?.isDocumentEdited = false
        scale = 1
        offset = CGPoint(x: bounds.midX, y: bounds.midY)
        addDefaultTimeline()
        applyCamera()
        noAnimation { updateOverlay() }
        updateHover()
    }

    @objc func openProject(_ sender: Any?) {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if let ext = UTType(filenameExtension: "cutboard") {
            panel.allowedContentTypes = [ext]
        } else {
            panel.allowedContentTypes = [.json]
        }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    _ = try await self.loadProjectHeadless(from: url)
                } catch {
                    if let win = self.window {
                        let alert = NSAlert()
                        alert.alertStyle = .warning
                        alert.messageText = "Failed to Open Project"
                        alert.informativeText = (error as? MCPError)?.message ?? error.localizedDescription
                        alert.beginSheetModal(for: win, completionHandler: nil)
                    }
                }
            }
        }
    }

    @objc func saveProject(_ sender: Any?) {
        if let url = currentProjectURL {
            writeProject(to: url)
            return
        }
        guard let window else { return }
        let panel = NSSavePanel()
        if let ext = UTType(filenameExtension: "cutboard") {
            panel.allowedContentTypes = [ext]
        }
        panel.nameFieldStringValue = "Untitled.cutboard"
        panel.canCreateDirectories = true
        panel.title = "Save Project"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            MainActor.assumeIsolated {
                self?.writeProject(to: url)
            }
        }
    }

    func saveProjectHeadless(to url: URL) throws -> Int {
        let savedItems: [CutboardProjectFile.Item] = items.map { item in
            let kind: String
            if item.isTimeline { kind = "timeline" }
            else if item.isAudio { kind = "audio" }
            else { kind = "video" }
            let audio = item.audio.map {
                CutboardProjectFile.AudioLink(
                    urlPath: $0.url.path,
                    zero: $0.zero,
                    rangeStart: $0.rangeStart,
                    rangeEnd: $0.rangeEnd
                )
            }
            return CutboardProjectFile.Item(
                id: item.id,
                kind: kind,
                urlPath: item.isTimeline ? nil : item.url.path,
                title: item.isTimeline ? item.title : nil,
                frame: CutboardProjectFile.Rect(item.frame),
                sourceStart: item.sourceStart,
                duration: item.duration,
                audio: audio,
                subtitles: item.subtitles.isEmpty ? nil : item.subtitles,
                timelineBaseY: item.isTimeline ? Double(item.timelineBaseY) : nil,
                markers: item.markers.isEmpty ? nil : item.markers,
                note: (item.note?.isEmpty ?? true) ? nil : item.note,
                audioGainDB: abs(item.audioGainDB) > 1e-4 ? item.audioGainDB : nil,
                audioFadeInSeconds: item.audioFadeInSeconds,
                audioFadeOutSeconds: item.audioFadeOutSeconds,
                trackLayer: item.isTimeline ? nil : item.trackLayer
            )
        }
        let savedGroups = groups.map {
            CutboardProjectFile.Group(
                id: $0.id,
                name: $0.name,
                members: $0.members.sorted { $0.uuidString < $1.uuidString },
                colorIndex: $0.colorIndex,
                note: ($0.note?.isEmpty ?? true) ? nil : $0.note
            )
        }
        let project = CutboardProjectFile(
            frameRateTitle: ProjectSettings.shared.frameRate.title,
            hideClipNames: ProjectSettings.shared.hideClipNames,
            showSubtitles: ProjectSettings.shared.showSubtitles,
            audioCrossfadeFrames: ProjectSettings.shared.audioCrossfadeFrames,
            camera: CutboardProjectFile.Camera(
                scale: Double(scale),
                offsetX: Double(offset.x),
                offsetY: Double(offset.y)
            ),
            items: savedItems,
            groups: savedGroups
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(project)
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        currentProjectURL = url
        window?.title = url.deletingPathExtension().lastPathComponent
        window?.representedURL = url
        window?.isDocumentEdited = false
        return data.count
    }

    private struct ProbedMediaInfo: Sendable {
        let duration: Double
        let aspect: CGFloat
        let hasVideo: Bool
        let hasAudio: Bool
    }

    private struct SharedAssetBox: @unchecked Sendable {
        let asset: AVURLAsset
    }

    private nonisolated static func probeMediaAsset(_ asset: AVURLAsset) async -> ProbedMediaInfo? {
        do {
            let cmDuration = try await asset.load(.duration)
            let duration = cmDuration.seconds.isFinite ? cmDuration.seconds : 0

            let videoTracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
            var hasVideo = false
            var aspect: CGFloat = 16.0 / 9.0
            if let track = videoTracks.first,
               let (natural, transform) = try? await track.load(.naturalSize, .preferredTransform) {
                let rotated = CGRect(origin: .zero, size: natural).applying(transform)
                let size = CGSize(width: abs(rotated.width), height: abs(rotated.height))
                aspect = size.width / max(size.height, 1)
                hasVideo = true
            }

            let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
            let hasAudio = !audioTracks.isEmpty

            return ProbedMediaInfo(
                duration: duration,
                aspect: aspect,
                hasVideo: hasVideo,
                hasAudio: hasAudio
            )
        } catch {
            return nil
        }
    }

    func loadProjectHeadless(from url: URL) async throws -> [String: Any] {
        guard activeTransaction == nil else {
            throw MCPError(message: "Cannot open a project while a transaction is active. Commit or roll back the transaction first.")
        }
        let project: CutboardProjectFile = try await Task.detached(priority: .userInitiated) {
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw MCPError(message: "Project file not found: \(url.path)")
            }
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode(CutboardProjectFile.self, from: data)
        }.value

        resetCanvasForProjectLoad()

        if let fr = FrameRate.all.first(where: { $0.title == project.frameRateTitle }) {
            ProjectSettings.shared.frameRate = fr
        }
        ProjectSettings.shared.hideClipNames = project.hideClipNames
        if let showSubs = project.showSubtitles {
            ProjectSettings.shared.showSubtitles = showSubs
        }
        if let cf = project.audioCrossfadeFrames {
            ProjectSettings.shared.audioCrossfadeFrames = cf
        }

        let mediaPaths = Set(project.items.compactMap { s -> String? in
            guard s.kind == "video" || s.kind == "audio",
                  let path = s.urlPath, !path.isEmpty else { return nil }
            return path
        })

        let probeResult: (
            existingPaths: Set<String>,
            assetBoxes: [String: SharedAssetBox],
            probes: [String: ProbedMediaInfo]
        ) = await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            var found: Set<String> = []
            found.reserveCapacity(mediaPaths.count)
            var uniqueByStdPath: [String: URL] = [:]
            uniqueByStdPath.reserveCapacity(mediaPaths.count)

            for path in mediaPaths where fm.fileExists(atPath: path) {
                found.insert(path)
                let fileURL = URL(fileURLWithPath: path)
                let stdPath = fileURL.standardizedFileURL.path
                if uniqueByStdPath[stdPath] == nil {
                    uniqueByStdPath[stdPath] = fileURL
                }
            }

            let uniqueEntries = Array(uniqueByStdPath)
            var assetBoxes: [String: SharedAssetBox] = [:]
            assetBoxes.reserveCapacity(uniqueEntries.count)
            for (stdPath, fileURL) in uniqueEntries {
                let asset = AVURLAsset(url: fileURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
                assetBoxes[stdPath] = SharedAssetBox(asset: asset)
            }

            var probes: [String: ProbedMediaInfo] = [:]
            probes.reserveCapacity(uniqueEntries.count)
            let maxConcurrent = 8

            await withTaskGroup(of: (String, ProbedMediaInfo?).self) { group in
                var nextIdx = 0
                func enqueueNext() {
                    guard nextIdx < uniqueEntries.count else { return }
                    let (stdPath, _) = uniqueEntries[nextIdx]
                    nextIdx += 1
                    guard let box = assetBoxes[stdPath] else { return }
                    group.addTask {
                        let info = await Self.probeMediaAsset(box.asset)
                        return (stdPath, info)
                    }
                }

                for _ in 0..<min(maxConcurrent, uniqueEntries.count) {
                    enqueueNext()
                }

                for await (stdPath, info) in group {
                    if let info {
                        probes[stdPath] = info
                    }
                    enqueueNext()
                }
            }

            return (found, assetBoxes, probes)
        }.value

        let existingPaths = probeResult.existingPaths
        var sharedAssets: [String: AVURLAsset] = probeResult.assetBoxes.mapValues(\.asset)
        let probes = probeResult.probes

        var missingFiles: [String] = []
        var missingSeen: Set<String> = []
        var readyCount = 0
        var legacyTimelineBlocks: [CanvasItem] = []

        for s in project.items {
            let savedRect = s.frame.cgRect
            switch s.kind {
            case "timeline":
                let block = CanvasItem(id: s.id, timelineAt: savedRect.origin)
                block.frame = savedRect
                block.title = s.title ?? "Timeline"
                if let baseY = s.timelineBaseY {
                    block.timelineBaseY = CGFloat(baseY)
                } else {
                    block.timelineBaseY = savedRect.minY
                    legacyTimelineBlocks.append(block)
                }
                block.trackEnvelopeTop = min(block.timelineBaseY, savedRect.minY)
                block.trackEnvelopeBottom = max(block.timelineBaseY + Timeline.defaultClipHeight * 1.5, savedRect.maxY)
                registry[block.id] = block
                items.append(block)

            case "video", "audio":
                let mediaPath = s.urlPath ?? ""
                let mediaURL = URL(fileURLWithPath: mediaPath)
                let stdPath = mediaURL.standardizedFileURL.path
                let exists = !mediaPath.isEmpty && existingPaths.contains(mediaPath)
                if !exists, !mediaPath.isEmpty, missingSeen.insert(mediaPath).inserted {
                    missingFiles.append(mediaPath)
                }
                let sharedAsset = exists ? sharedAssets[stdPath] : nil
                let item = s.kind == "audio"
                    ? CanvasItem(id: s.id, audioFileAt: mediaURL, origin: savedRect.origin, asset: sharedAsset)
                    : CanvasItem(id: s.id, url: mediaURL, origin: savedRect.origin, asset: sharedAsset)
                registry[item.id] = item
                items.append(item)

                if exists, let probe = probes[stdPath] {
                    item.applyPreloadedMetadata(
                        duration: probe.duration,
                        aspect: probe.aspect,
                        hasVideo: probe.hasVideo,
                        hasAudio: probe.hasAudio
                    )
                } else {
                    item.applyPreloadedMetadata(
                        duration: 0,
                        aspect: 16.0 / 9.0,
                        hasVideo: false,
                        hasAudio: false
                    )
                }

                if item.state == .ready {
                    readyCount += 1
                }
                if let sa = s.audio {
                    let aURL = URL(fileURLWithPath: sa.urlPath)
                    let aStdPath = aURL.standardizedFileURL.path
                    let audioAsset: AVURLAsset
                    if aStdPath == stdPath {
                        audioAsset = item.asset
                    } else if let cachedAudioAsset = sharedAssets[aStdPath] {
                        audioAsset = cachedAudioAsset
                    } else {
                        let newAsset = AVURLAsset(url: aURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
                        sharedAssets[aStdPath] = newAsset
                        audioAsset = newAsset
                    }
                    item.audio = LinkedAudio(
                        asset: audioAsset,
                        url: aURL,
                        zero: sa.zero,
                        rangeStart: sa.rangeStart,
                        rangeEnd: sa.rangeEnd
                    )
                } else {
                    item.audio = nil
                }
                item.restore(sourceStart: s.sourceStart, duration: s.duration, frame: savedRect)
                item.audioGainDB = min(max(s.audioGainDB ?? 0.0, -60.0), 24.0)
                item.audioFadeInSeconds = s.audioFadeInSeconds.map { max(0.0, min($0, 10.0)) }
                item.audioFadeOutSeconds = s.audioFadeOutSeconds.map { max(0.0, min($0, 10.0)) }
                item.subtitles = s.subtitles ?? []
                item.markers = s.markers ?? []
                item.note = s.note
                item.trackLayer = s.trackLayer

            default:
                continue
            }
        }

        // For legacy v1 timeline blocks without timelineBaseY, infer from primary seed clip.
        for block in legacyTimelineBlocks {
            let f = block.frame
            let seeds = items.filter {
                !$0.isTimeline && $0.state == .ready
                    && abs($0.frame.minX - f.maxX) < 0.5
                    && $0.frame.minY < f.maxY && $0.frame.maxY > f.minY
            }
            let videoSeeds = seeds.filter { $0.kind == .video }
            if let primary = (videoSeeds.isEmpty ? seeds : videoSeeds).min(by: { $0.frame.minY < $1.frame.minY }) {
                block.timelineBaseY = primary.frame.minY
            } else {
                block.timelineBaseY = block.frame.minY
            }
            block.trackEnvelopeTop = min(block.timelineBaseY, block.frame.minY)
            block.trackEnvelopeBottom = max(block.timelineBaseY + Timeline.defaultClipHeight * 1.5, block.frame.maxY)
        }

        groups = project.groups.compactMap { g in
            let validMembers = Set(g.members.filter { registry[$0] != nil })
            guard !validMembers.isEmpty else { return nil }
            return CanvasGroup(id: g.id, name: g.name, members: validMembers, colorIndex: g.colorIndex, note: g.note)
        }
        var maxGroupNum = groups.count
        for g in groups {
            if g.name.hasPrefix("Group "), let n = Int(g.name.dropFirst("Group ".count)) {
                maxGroupNum = max(maxGroupNum, n)
            }
        }
        groupCounter = maxGroupNum

        scale = min(max(CGFloat(project.camera.scale), minScale), maxScale)
        offset = CGPoint(x: project.camera.offsetX, y: project.camera.offsetY)
        didInitialCenter = true

        currentProjectURL = url
        window?.title = url.deletingPathExtension().lastPathComponent
        window?.representedURL = url
        window?.isDocumentEdited = false
        window?.undoManager?.removeAllActions()

        applyCamera()
        syncTranscriptPanelIfVisible()
        return [
            "path": url.path,
            "item_count": items.count,
            "loaded_media_count": readyCount,
            "missing_files": missingFiles,
            "group_count": groups.count,
            "frame_rate": ProjectSettings.shared.frameRate.title,
        ]
    }

    private func writeProject(to url: URL) {
        do {
            _ = try saveProjectHeadless(to: url)
        } catch {
            if let window {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "Failed to Save Project"
                alert.informativeText = error.localizedDescription
                alert.beginSheetModal(for: window, completionHandler: nil)
            }
        }
    }

    @objc func importXML(_ sender: Any?) {
        guard let window else { return }
        let panel = NSOpenPanel()
        var types: [UTType] = [.xml]
        if let fcpxml = UTType(filenameExtension: "fcpxml") { types.insert(fcpxml, at: 0) }
        if let fcpxmld = UTType(filenameExtension: "fcpxmld") { types.insert(fcpxmld, at: 1) }
        panel.allowedContentTypes = types
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.title = "Import XML File (FCPXML)"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                self.layoutSubtreeIfNeeded()
                self.importFCPXMLsInteractive([url], at: nil, focusOnSuccess: true)
            }
        }
    }

    @objc func importVideo(_ sender: Any?) {
        guard let window else { return }
        let panel = NSOpenPanel()
        var types: [UTType] = [.movie, .audio, .xml]
        if let fcpxml = UTType(filenameExtension: "fcpxml") { types.append(fcpxml) }
        if let fcpxmld = UTType(filenameExtension: "fcpxmld") { types.append(fcpxmld) }
        panel.allowedContentTypes = types
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK else { return }
            let urls = panel.urls
            MainActor.assumeIsolated { self?.importVideos(urls) }
        }
    }

    /// Add files (video, audio, or FCPXML from DaVinci Resolve) at the center of the current view.
    func importVideos(_ urls: [URL]) {
        let fcpxml = urls.filter(isFCPXML)
        let videos = urls.filter(isVideo)
        guard !fcpxml.isEmpty || !videos.isEmpty else { return }
        layoutSubtreeIfNeeded()
        let center = toWorld(viewCenter)
        if !videos.isEmpty { addVideos(videos, at: center) }
        if !fcpxml.isEmpty { importFCPXMLsInteractive(fcpxml, at: nil, focusOnSuccess: true) }
    }

    // MARK: - Items

    /// Clips are placed as tracks stacked vertically: left edge at `anchor`
    /// (start on the time scale), with grid spacing between tracks.
    private func addVideos(_ urls: [URL], at anchor: CGPoint, after previous: CanvasItem? = nil) {
        MediaCache.shared.invalidateInMemoryKeys(for: urls)
        WaveformCache.shared.invalidate(urls: urls)
        let h = Timeline.defaultClipHeight * 1.5, gap = Timeline.secondWidth * 5 // room for ruler, group header, and file name
        let total = CGFloat(urls.count) * h + CGFloat(urls.count - 1) * gap
        var x = Timeline.snap(anchor.x)
        var y0 = Timeline.snap(anchor.y - total / 2)
        // Dropped near a clip's end — place immediately after it on the same track.
        let reach = (clipSnapDistance * 2.5) / scale
        if let prev = previous ?? items.last(where: {
            abs(anchor.x - $0.frame.maxX) <= reach && anchor.y >= $0.frame.minY && anchor.y <= $0.frame.maxY
        }) {
            x = prev.frame.maxX
            y0 = prev.frame.minY
        }
        recordUndo(snapshot(), name: urls.count == 1 ? "Add Clip" : "Add Clips")
        var newIDs: Set<UUID> = []
        for (i, url) in urls.enumerated() {
            let origin = CGPoint(x: x, y: y0 + CGFloat(i) * (h + gap))
            let item = isAudioFile(url) ? CanvasItem(audioFileAt: url, origin: origin) : CanvasItem(url: url, origin: origin)
            registry[item.id] = item
            items.append(item)
            newIDs.insert(item.id)
            noAnimation { worldLayer.addSublayer(item.layer) }
            Task { [weak self] in
                await item.load()
                self?.itemDidLoad(item)
            }
        }
        selection = newIDs
        noAnimation { updateOverlay() }
    }

    func itemDidLoad(_ item: CanvasItem) {
        guard items.contains(where: { $0 === item }) else { return }
        noAnimation { updateOverlay() }
        updateFilmstrips()
        updateHover()
    }

    func item(with id: UUID) -> CanvasItem? {
        items.first { $0.id == id }
    }

    /// Offset for a group of dragged clips with snapping:
    /// 1) group start snaps to a neighbor's end, and group end snaps to a neighbor's start
    ///    (clips snap flush even when duration is non-integer);
    /// 2) when snapped to a clip, the top aligns to its track;
    /// 3) otherwise snaps to grid dots.
    private func snappedMoveDelta(raw: CGSize, origins: [UUID: CGPoint], free: Bool) -> CGSize {
        let moving = items.filter { origins[$0.id] != nil }
        guard let first = moving.first else { return raw }
        let box = moving.dropFirst().reduce(CGRect(origin: origins[first.id]!, size: first.frame.size)) {
            $0.union(CGRect(origin: origins[$1.id]!, size: $1.frame.size))
        }
        let moved = box.offsetBy(dx: raw.width, dy: raw.height)

        // ⌘ disables magnets, but start still snaps to a project frame boundary.
        if free {
            noAnimation { snapGuide.isHidden = true }
            let fps = ProjectSettings.shared.frameRate.fps
            return CGSize(width: Timeline.snapToFrame(moved.minX, fps: fps) - box.minX, height: raw.height)
        }

        var dx = Timeline.snap(moved.minX) - box.minX
        var dy = Timeline.snap(moved.minY) - box.minY

        let t = clipSnapDistance / scale

        // X and Y magnets are evaluated independently and can trigger simultaneously:
        // a clip can snap end-to-end after a left neighbor while sitting flush under a clip above.
        // Nearest candidate wins on each axis; without a magnet, grid snapping applies.
        var bestX: (dist: CGFloat, dx: CGFloat, guideX: CGFloat, clip: CGRect, chain: Bool)?
        var bestY: (dist: CGFloat, dy: CGFloat, guideY: CGFloat, clip: CGRect)?
        func offerX(_ edge: CGFloat, _ target: CGFloat, _ f: CGRect, chain: Bool) {
            let d = abs(edge - target)
            if d < t, d < (bestX?.dist ?? .greatestFiniteMagnitude) {
                bestX = (d, target - edge + (moved.minX - box.minX), target, f, chain)
            }
        }
        func offerY(_ edge: CGFloat, _ target: CGFloat, _ f: CGRect, limit: CGFloat = 0) {
            let d = abs(edge - target)
            if d < max(t, limit), d < (bestY?.dist ?? .greatestFiniteMagnitude) {
                bestY = (d, target - edge + (moved.minY - box.minY), target, f)
            }
        }

        for other in items where origins[other.id] == nil {
            // For a Timeline block, clips snap to its working area — below the ruler bar.
            let f = other.isTimeline ? timelineContentRect(other) : other.frame
            let nearRow = moved.maxY >= f.minY - f.height && moved.minY <= f.maxY + f.height
            let overlapX = moved.maxX > f.minX && moved.minX < f.maxX
            let nearX = moved.maxX >= f.minX - t && moved.minX <= f.maxX + t

            // X: flush after/before a clip (chain) and aligning starts/ends.
            if nearRow {
                offerX(moved.minX, f.maxX, f, chain: true)
                offerX(moved.maxX, f.minX, f, chain: true)
            }
            if !other.isTimeline, overlapX || nearX {
                offerX(moved.minX, f.minX, f, chain: false)
                offerX(moved.maxX, f.maxX, f, chain: false)
            }

            // Y: flush below/above a clip (layers) and same track (top to top).
            if overlapX, !other.isTimeline {
                offerY(moved.minY, f.maxY, f)
                offerY(moved.maxY, f.minY, f)
            }
            if nearX { offerY(moved.minY, f.minY, f) }
        }

        // Snapped flush to a clip — pull top toward its track with a stronger magnet
        // (unless there is a closer Y candidate, such as a layer).
        if let x = bestX, x.chain {
            offerY(moved.minY, x.clip.minY, x.clip, limit: max(t * 3, Timeline.secondWidth * 2))
        }

        if let x = bestX { dx = x.dx }
        if let y = bestY { dy = y.dy }

        // Guides: vertical for X magnet, horizontal for Y magnet. Both can show at once.
        let snapped = box.offsetBy(dx: dx, dy: dy)
        let path = CGMutablePath()
        if let x = bestX {
            let sx = x.guideX * scale + offset.x
            let top = min(snapped.minY, x.clip.minY), bottom = max(snapped.maxY, x.clip.maxY)
            path.move(to: CGPoint(x: sx, y: top * scale + offset.y - 8))
            path.addLine(to: CGPoint(x: sx, y: bottom * scale + offset.y + 8))
        }
        if let y = bestY {
            let sy = y.guideY * scale + offset.y
            let left = min(snapped.minX, y.clip.minX), right = max(snapped.maxX, y.clip.maxX)
            path.move(to: CGPoint(x: left * scale + offset.x - 8, y: sy))
            path.addLine(to: CGPoint(x: right * scale + offset.x + 8, y: sy))
        }
        let hasGuide = bestX != nil || bestY != nil
        noAnimation { snapGuide.path = path; snapGuide.isHidden = !hasGuide }
        return CGSize(width: dx, height: dy)
    }

    /// Clip edge near cursor (screen coordinates): left/right trims,
    /// top/bottom resizes height. Ignored on very narrow/short clips on screen.
    private func edgeHit(screen p: CGPoint) -> (item: CanvasItem, edge: Edge)? {
        for item in items.reversed() {
            let r = toScreen(item.frame)
            guard r.insetBy(dx: -edgeTolerance, dy: -edgeTolerance).contains(p) else { continue }
            if isLocked(item) { if r.contains(p) { return nil } else { continue } }
            if item.state == .ready, r.width >= edgeTolerance * 4, p.y >= r.minY, p.y <= r.maxY {
                if abs(p.x - r.minX) <= edgeTolerance { return (item, .left) }
                if abs(p.x - r.maxX) <= edgeTolerance { return (item, .right) }
            }
            if r.height >= edgeTolerance * 4, p.x >= r.minX, p.x <= r.maxX {
                if abs(p.y - r.minY) <= edgeTolerance { return (item, .top) }
                if abs(p.y - r.maxY) <= edgeTolerance { return (item, .bottom) }
            }
            if r.contains(p) { return nil } // cursor is inside a topmost clip — not an edge
        }
        return nil
    }

    // MARK: - Trim

    /// While trimming, preview (or mini-player above cursor) shows the edge frame:
    /// new first frame for the left edge, new last frame for the right edge.
    private func showTrimFrame(_ item: CanvasItem, edge: Edge, cursor: CGPoint) {
        let rate = ProjectSettings.shared.frameRate
        let oneFrame = 1 / rate.fps
        let isLeft = edge == .left
        let sourceTime = isLeft ? item.sourceStart : max(item.sourceStart, item.sourceStart + item.duration - oneFrame)
        miniPlayer.labelOverride = "\(isLeft ? "In" : "Out") \(rate.timecode(sourceTime))"
            + " · dur. \(rate.timecode(item.duration))"
        miniPlayer.showFrame(item: item, sourceTime: sourceTime, cursor: cursor, bounds: bounds)
    }

    private func showSlipFrame(_ item: CanvasItem, delta: Double, cursor: CGPoint) {
        guard item.kind == .video else { return }
        let rate = ProjectSettings.shared.frameRate
        let sign = delta > 1e-6 ? "+" : (delta < -1e-6 ? "−" : "")
        miniPlayer.labelOverride = "Slip \(sign)\(rate.timecode(abs(delta))) · In \(rate.timecode(item.sourceStart)) – Out \(rate.timecode(item.sourceStart + item.duration))"
        miniPlayer.showFrame(item: item, sourceTime: item.sourceStart, cursor: cursor, bounds: bounds)
    }

    private func beginTrim(_ item: CanvasItem, edge: Edge) -> TrimState {
        // Previous segment in the player is no longer valid.
        if playingChain.contains(where: { $0 === item }) { stopPlayback() }
        miniPlayer.detach(itemID: item.id)

        let f = item.frame
        let sameRow = items.filter { $0 !== item && $0.frame.maxY > f.minY && $0.frame.minY < f.maxY }
        let prev = sameRow.filter { $0.frame.maxX <= f.minX + 0.01 }.map(\.frame.maxX).max() ?? -.greatestFiniteMagnitude
        let next = sameRow.filter { $0.frame.minX >= f.maxX - 0.01 }.map(\.frame.minX).min() ?? .greatestFiniteMagnitude
        return TrimState(itemID: item.id, edge: edge, sourceStart: item.sourceStart, duration: item.duration,
                         minX: f.minX, prevLimit: prev, nextLimit: next)
    }

    /// Move edge in project frame increments. Cannot be shorter than one frame, go past file bounds,
    /// or overlap a neighboring clip on the same track. Snaps when near a neighbor's edge.
    private func updateTrim(_ item: CanvasItem, _ st: TrimState, toWorldX x: CGFloat) {
        let fps = ProjectSettings.shared.frameRate.fps
        let oneFrame = 1 / fps
        let sw = Timeline.secondWidth
        let magnet = clipSnapDistance / scale

        switch st.edge {
        case .right:
            var end = x
            if abs(end - st.nextLimit) <= magnet { end = st.nextLimit }
            var dur = Double((end - st.minX) / sw)
            if end != st.nextLimit { dur = (dur * fps).rounded() / fps }
            let maxBySource = item.fileDuration - st.sourceStart
            let maxByNeighbor = Double((st.nextLimit - st.minX) / sw)
            dur = min(max(dur, oneFrame), maxBySource, maxByNeighbor)
            item.trim(sourceStart: st.sourceStart, duration: dur, minX: st.minX)
        case .left:
            var start = x
            if abs(start - st.prevLimit) <= magnet { start = st.prevLimit }
            var delta = Double((start - st.minX) / sw) // >0 shortens, <0 lengthens
            if start != st.prevLimit { delta = (delta * fps).rounded() / fps }
            let minDelta = max(-st.sourceStart, Double((st.prevLimit - st.minX) / sw))
            delta = min(max(delta, minDelta), st.duration - oneFrame)
            item.trim(sourceStart: st.sourceStart + delta, duration: st.duration - delta,
                      minX: st.minX + CGFloat(delta) * sw)
        default:
            break
        }
        if let ph = playhead, ph.itemID == item.id { playhead = (item.id, min(max(ph.time, 0), item.duration)) }
    }

    /// Topmost object under a point (last added is drawn on top).
    private func hitTest(world p: CGPoint) -> CanvasItem? {
        items.last { $0.visualFrame.contains(p) }
    }

    // MARK: - Drag & drop

    private func contentType(_ url: URL) -> UTType? {
        guard url.isFileURL else { return nil }
        return (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType)
            ?? UTType(filenameExtension: url.pathExtension)
    }

    /// Video or audio file (mp3, wav, m4a, aiff…) that can be placed on the canvas.
    func isVideo(_ url: URL) -> Bool {
        guard let type = contentType(url) else { return false }
        return type.conforms(to: .movie) || type.conforms(to: .audio)
    }

    /// Audio-only file — becomes an audio clip.
    func isAudioFile(_ url: URL) -> Bool {
        guard let type = contentType(url) else { return false }
        return type.conforms(to: .audio) && !type.conforms(to: .movie)
    }

    /// FCPXML project file (DaVinci Resolve / Final Cut Pro).
    private func isFCPXML(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let ext = url.pathExtension.lowercased()
        if ext == "fcpxml" || ext == "fcpxmld" { return true }
        if ext == "xml", let fh = try? FileHandle(forReadingFrom: url) {
            let head = (try? fh.read(upToCount: 512)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
            try? fh.close()
            return head.contains("<fcpxml")
        }
        return false
    }

    private func videoURLs(from pasteboard: NSPasteboard) -> [URL] {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self],
                                          options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.filter { isVideo($0) || isFCPXML($0) }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !videoURLs(from: sender.draggingPasteboard).isEmpty else { return [] }
        noAnimation { dropHighlight.isHidden = false }
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        videoURLs(from: sender.draggingPasteboard).isEmpty ? [] : .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        noAnimation { dropHighlight.isHidden = true }
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        noAnimation { dropHighlight.isHidden = true }
        let urls = videoURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty else { return false }
        let p = convert(sender.draggingLocation, from: nil)
        let world = toWorld(p)
        let fcpxml = urls.filter(isFCPXML)
        let videos = urls.filter(isVideo)
        if !videos.isEmpty { addVideos(videos, at: world) }
        if !fcpxml.isEmpty { importFCPXMLsInteractive(fcpxml, at: world, focusOnSuccess: false) }
        window?.makeKeyAndOrderFront(nil)
        return true
    }


    // MARK: - Helpers

    func noAnimation(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }
}

extension CanvasView: NSTextFieldDelegate {
    func controlTextDidEndEditing(_ obj: Notification) {
        endRename(commit: true)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            endRename(commit: false)
            return true
        }
        return false
    }
}

extension CanvasView: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(undo(_:)):
            let um = window?.undoManager
            menuItem.title = (um?.canUndo == true && !(um?.undoActionName.isEmpty ?? true))
                ? "Undo \(um!.undoActionName)" : "Undo"
            return um?.canUndo == true && isIdle
        case #selector(redo(_:)):
            let um = window?.undoManager
            menuItem.title = (um?.canRedo == true && !(um?.redoActionName.isEmpty ?? true))
                ? "Redo \(um!.redoActionName)" : "Redo"
            return um?.canRedo == true && isIdle
        case #selector(delete(_:)): return !selection.isEmpty
        case #selector(selectAll(_:)): return !items.isEmpty
        case #selector(copy(_:)): return !selection.isEmpty || menuItem.representedObject is CanvasItem
        case #selector(paste(_:)): return !videoURLs(from: NSPasteboard.general).isEmpty
        case #selector(showClipInfo(_:)): return targetItem(menuItem).map { !$0.isTimeline } ?? false
        case #selector(exportTimeline(_:)): return targetBlock(menuItem) != nil
        case #selector(exportFCPXML(_:)): return targetBlock(menuItem) != nil
        case #selector(transcribeTimelineClips(_:)):
            return targetBlock(menuItem).map {
                attachedClips(to: $0).contains { $0.state == .ready && ($0.audibleRange != nil || $0.isAudio) }
            } ?? false
        case #selector(groupSelection(_:)): return !selection.isEmpty
        case #selector(detachAudio(_:)):
            return targetItem(menuItem).map { $0.kind == .video && $0.audibleRange != nil } ?? false
        case #selector(mergeAudio(_:)): return mergePair() != nil
        case #selector(ungroupSelection(_:)): return groups.contains { !$0.members.isDisjoint(with: selection) }
        case #selector(togglePreview(_:)):
            menuItem.state = isPreviewVisible ? .on : .off
            return true
        case #selector(toggleFullscreenPreview(_:)):
            menuItem.state = isFullscreenPreviewVisible ? .on : .off
            return true
        case #selector(toggleTrimEditMode(_:)):
            menuItem.state = isTrimEditMode ? .on : .off
            return isIdle
        case #selector(trimStartToPlayhead(_:)), #selector(trimEndToPlayhead(_:)):
            guard isIdle, let ph = playhead, let item = item(with: ph.itemID) else { return false }
            return item.state == .ready && !item.isTimeline && !isLocked(item)
        default: return true
        }
    }
}
