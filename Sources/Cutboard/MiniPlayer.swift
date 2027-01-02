import AppKit
import AVFoundation

/// Mini player overlay for scrubbing and playing clips on the canvas.
/// Single shared instance across the canvas — only one stream decodes at a time.
/// Horizontal cursor position over a clip maps to time (hover-scrub).
/// Shows the frame under the cursor without playing.
@MainActor
final class MiniPlayer {
    let layer = CALayer()

    /// Shared player: the floating preview attaches to this same instance (single decoder).
    let player = AVPlayer()

    /// Whether to show the overlay player (always visible except when the floating `PreviewPanel` is open).
    var showsOverlay = true {
        didSet {
            videoLayer.player = showsOverlay ? player : nil
            setOverlayHidden(!showsOverlay)
            if showsOverlay, lastBounds.width > 0 {
                layoutPinned(bounds: lastBounds)
            }
        }
    }
    /// Called when the attached clip changes (updates preview title and aspect ratio).
    var onAttach: ((CanvasItem) -> Void)?
    /// Called when the displayed time changes: (local time within clip, clip duration).
    var onTime: ((Double, Double) -> Void)?

    /// Timecode display parameters: when a clip is part of an end-to-end chain,
    /// timecode is measured from the start of the chain. `displayOffset` is the clip's
    /// start in the chain; `displayTotal` is the chain's total duration (0 = clip only).
    var displayOffset: Double = 0
    var displayTotal: Double = 0
    /// Custom label replacing the timecode (e.g. during trim: "Start 0:03:12").
    var labelOverride: String?
    private var lastShownSource: Double = -1
    private var lastDisplayedTime: Double = 0
    private var playingHasVideo = false

    private(set) var currentAspect: CGFloat = 16.0 / 9.0
    private(set) var currentDuration: Double = 0
    private(set) var currentName: String?
    private var isActive = false

    /// Playback is active (Spacebar). Hovering does not scrub while playing.
    private(set) var isPlaying = false {
        didSet {
            if isPlaying != oldValue {
                updatePlayPauseIcon()
                onPlayingChanged?(isPlaying)
            }
        }
    }
    var onPlayingChanged: ((Bool) -> Void)?
    private var playAfterSeek = false
    /// Clip reached the end of playback.
    var onPlaybackEnded: (() -> Void)?
    private var endObserver: NSObjectProtocol?
    private let content = CALayer()
    private let videoLayer: AVPlayerLayer
    private let timeLabel = CATextLayer()
    private let barBackground = CALayer()
    private let barFill = CALayer()
    private let subtitleBackground = CALayer()
    private let subtitleLabel = CATextLayer()
    private var currentSubtitle: String?
    private let playPauseLayer = CALayer()
    private let playPauseIcon = CALayer()
    private let playPauseSize: CGFloat = 52
    private let fullscreenLayer = CALayer()
    private let fullscreenIcon = CALayer()
    private let fullscreenSize: CGFloat = 24
    private(set) var isHovered = false
    /// Pinned viewport origin (screen coordinates); initialized on first display
    /// and updated when the user drags the viewport with the mouse.
    private var pinnedOrigin: CGPoint?
    private var lastBounds: CGRect = .zero

    private var itemID: UUID?
    private var duration: Double = 0
    /// Clip start offset within the source file (non-zero after a razor cut).
    private var sourceStart: Double = 0
    private var aspect: CGFloat = 16.0 / 9.0
    private var lastRequestedTime: Double = -1

    private var isSeeking = false
    private var pendingSeek: CMTime?
    private var statusObservation: NSKeyValueObservation?
    private var timeObserver: Any?

    private let maxWidth: CGFloat = 480
    private let maxHeight: CGFloat = 360
    private let gap: CGFloat = 16

    init() {
        player.isMuted = true
        player.actionAtItemEnd = .none
        player.automaticallyWaitsToMinimizeStalling = false

        videoLayer = AVPlayerLayer(player: showsOverlay ? player : nil)
        videoLayer.videoGravity = .resizeAspect
        videoLayer.backgroundColor = NSColor.black.cgColor

        layer.isHidden = false
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowOpacity = 0.55
        layer.shadowRadius = 14
        layer.shadowOffset = CGSize(width: 0, height: -4)

        content.cornerRadius = 8
        content.masksToBounds = true
        content.borderWidth = 1
        content.borderColor = NSColor(white: 1, alpha: 0.14).cgColor
        content.backgroundColor = NSColor.black.cgColor
        layer.addSublayer(content)
        content.addSublayer(videoLayer)

        barBackground.backgroundColor = NSColor(white: 1, alpha: 0.2).cgColor
        barFill.backgroundColor = NSColor(calibratedRed: 0.05, green: 0.6, blue: 1, alpha: 1).cgColor
        content.addSublayer(barBackground)
        content.addSublayer(barFill)

        timeLabel.fontSize = 12
        timeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        timeLabel.foregroundColor = NSColor.white.cgColor
        timeLabel.backgroundColor = NSColor(white: 0, alpha: 0.55).cgColor
        timeLabel.cornerRadius = 4
        timeLabel.alignmentMode = .center
        content.addSublayer(timeLabel)

        subtitleBackground.backgroundColor = NSColor(white: 0, alpha: 0.72).cgColor
        subtitleBackground.cornerRadius = 6
        subtitleBackground.isHidden = true
        subtitleLabel.fontSize = 14
        subtitleLabel.font = NSFont.systemFont(ofSize: 14, weight: .medium)
        subtitleLabel.foregroundColor = NSColor.white.cgColor
        subtitleLabel.alignmentMode = .center
        subtitleLabel.isWrapped = true
        subtitleLabel.truncationMode = .end
        subtitleBackground.addSublayer(subtitleLabel)
        content.addSublayer(subtitleBackground)

        playPauseLayer.backgroundColor = NSColor(white: 0, alpha: 0.58).cgColor
        playPauseLayer.borderWidth = 1
        playPauseLayer.borderColor = NSColor(white: 1, alpha: 0.24).cgColor
        playPauseLayer.cornerRadius = playPauseSize / 2
        playPauseLayer.isHidden = true
        playPauseIcon.contentsGravity = .resizeAspect
        playPauseLayer.addSublayer(playPauseIcon)
        content.addSublayer(playPauseLayer)
        updatePlayPauseIcon()

        fullscreenLayer.backgroundColor = NSColor(white: 0, alpha: 0.58).cgColor
        fullscreenLayer.borderWidth = 1
        fullscreenLayer.borderColor = NSColor(white: 1, alpha: 0.24).cgColor
        fullscreenLayer.cornerRadius = 5
        fullscreenLayer.isHidden = true
        let fsCfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(hierarchicalColor: .white))
        fullscreenIcon.contents = NSImage(
            systemSymbolName: "arrow.up.left.and.arrow.down.right",
            accessibilityDescription: "Fullscreen Preview"
        )?.withSymbolConfiguration(fsCfg)
        fullscreenIcon.contentsGravity = .resizeAspect
        fullscreenLayer.addSublayer(fullscreenIcon)
        content.addSublayer(fullscreenLayer)

        for l in [layer, content, videoLayer, timeLabel, barBackground, barFill,
                  subtitleBackground, subtitleLabel, playPauseLayer, playPauseIcon,
                  fullscreenLayer, fullscreenIcon] {
            l.actions = ["position": NSNull(), "bounds": NSNull(), "hidden": NSNull(),
                         "contents": NSNull(), "frame": NSNull()]
        }

        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 60), queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, !self.isSeeking, !self.playAfterSeek, self.pendingSeek == nil else { return }
                self.updateProgress(time.seconds - self.sourceStart)
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main
        ) { [weak self] note in
            let ended = note.object as AnyObject?
            MainActor.assumeIsolated {
                guard let self, self.isPlaying, ended === self.player.currentItem else { return }
                self.stop()
                self.onPlaybackEnded?()
            }
        }
    }

    var isVisible: Bool { !layer.isHidden }

    func setContentsScale(_ scale: CGFloat) {
        timeLabel.contentsScale = scale
        videoLayer.contentsScale = scale
        playPauseIcon.contentsScale = scale
        fullscreenIcon.contentsScale = scale
        subtitleLabel.contentsScale = scale
    }

    func setSubtitle(_ text: String?) {
        let normalized = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = (ProjectSettings.shared.showSubtitles && normalized?.isEmpty == false) ? normalized : nil
        guard currentSubtitle != effective || subtitleBackground.isHidden == (effective != nil) else { return }
        currentSubtitle = effective
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layoutSubtitle()
        CATransaction.commit()
    }

    private func layoutSubtitle() {
        let w = content.bounds.width
        let h = content.bounds.height
        guard ProjectSettings.shared.showSubtitles,
              let text = currentSubtitle, !text.isEmpty, w > 40, h > 40 else {
            subtitleBackground.isHidden = true
            return
        }
        let font = NSFont.systemFont(ofSize: 14, weight: .medium)
        let padX: CGFloat = 10
        let padY: CGFloat = 5
        let maxTextW = max(60, w - 24 - padX * 2)
        let measured = (text as NSString).boundingRect(
            with: CGSize(width: maxTextW, height: max(40, h * 0.4)),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        )
        let textW = ceil(min(measured.width, maxTextW))
        let textH = ceil(measured.height)
        let boxW = textW + padX * 2
        let boxH = textH + padY * 2
        let boxX = ((w - boxW) / 2).rounded()
        let boxY = max(8, h - 3 - 8 - 19 - 8 - boxH).rounded()

        subtitleBackground.isHidden = false
        subtitleBackground.frame = CGRect(x: boxX, y: boxY, width: boxW, height: boxH)
        subtitleLabel.string = text
        subtitleLabel.frame = CGRect(x: padX, y: padY, width: textW, height: textH)
    }

    func ensureVisible(bounds: CGRect) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        lastBounds = bounds
        guard showsOverlay else {
            setOverlayHidden(true)
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.isHidden = false
        layoutPinned(bounds: bounds)
        CATransaction.commit()
    }

    func hitTest(screen p: CGPoint) -> Bool {
        guard showsOverlay, !layer.isHidden else { return false }
        return layer.frame.contains(p)
    }

    func playPauseHitTest(screen p: CGPoint) -> Bool {
        guard showsOverlay, !layer.isHidden else { return false }
        let local = CGPoint(x: p.x - layer.frame.minX, y: p.y - layer.frame.minY)
        return playPauseLayer.frame.contains(local)
    }

    func fullscreenHitTest(screen p: CGPoint) -> Bool {
        guard showsOverlay, !layer.isHidden else { return false }
        let local = CGPoint(x: p.x - layer.frame.minX, y: p.y - layer.frame.minY)
        return fullscreenLayer.frame.insetBy(dx: -4, dy: -4).contains(local)
    }

    func setHovered(_ hovered: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playPauseLayer.isHidden = !hovered
        fullscreenLayer.isHidden = !hovered
        CATransaction.commit()
    }

    func move(to origin: CGPoint, bounds: CGRect) {
        lastBounds = bounds
        pinnedOrigin = origin
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layoutPinned(bounds: bounds)
        CATransaction.commit()
    }

    private func updatePlayPauseIcon() {
        let name = isPlaying ? "pause.fill" : "play.fill"
        let cfg = NSImage.SymbolConfiguration(pointSize: 20, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(hierarchicalColor: .white))
        if let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg) {
            playPauseIcon.contents = img
        }
        // Visually nudge the Play triangle slightly right so it looks centered in the circle.
        let iconSize: CGFloat = 22
        let offsetX: CGFloat = isPlaying ? 0 : 2
        playPauseIcon.frame = CGRect(
            x: (playPauseSize - iconSize) / 2 + offsetX,
            y: (playPauseSize - iconSize) / 2,
            width: iconSize,
            height: iconSize
        )
    }

    /// Display a frame inside an already-built composition (without replacing it in `AVPlayer`).
    func scrubSequence(_ playerItem: AVPlayerItem, name: String, to time: Double, total: Double, aspect: CGFloat, bounds: CGRect) {
        let reusing = (player.currentItem === playerItem)
        itemID = nil
        duration = total
        sourceStart = 0
        displayOffset = 0
        displayTotal = total
        self.aspect = aspect
        currentAspect = aspect
        currentDuration = total
        currentName = name
        isActive = true
        lastBounds = bounds
        if !reusing {
            isSeeking = false
            pendingSeek = nil
            lastRequestedTime = -1
            playerItem.preferredForwardBufferDuration = 2
            observeStatus(of: playerItem)
            player.replaceCurrentItem(with: playerItem)
        }
        if showsOverlay {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.isHidden = false
            layoutPinned(bounds: bounds)
            CATransaction.commit()
        }
        let rate = ProjectSettings.shared.frameRate
        let target = min(rate.quantize(max(0, time)), rate.quantize(max(0, total - 1 / rate.fps)))
        if abs(target - lastRequestedTime) > 1e-6 {
            lastRequestedTime = target
            lastDisplayedTime = target
            updateProgress(target)
            seek(to: CMTime(seconds: target, preferredTimescale: 60000))
        } else {
            updateProgress(target)
        }
    }

    /// - Parameters:
    ///   - fraction: cursor position across the clip width, 0...1
    ///   - cursor: cursor position in view coordinates
    ///   - bounds: view bounds (keeps the player inside the window)
    func show(item: CanvasItem, fraction: Double, cursor: CGPoint, bounds: CGRect) {
        if itemID != item.id { attach(item) }

        isActive = true
        if showsOverlay {
            lastBounds = bounds
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.isHidden = false
            layoutPinned(bounds: bounds)
            CATransaction.commit()
        }

        // Quantize time to the project frame rate: show the exact frame under the cursor.
        let rate = ProjectSettings.shared.frameRate
        let lastFrame = rate.quantize(max(0, duration - 1 / rate.fps))
        let target = min(rate.quantize(fraction * duration), lastFrame)
        // Seek only when the frame changes; vertical cursor movement does nothing.
        if abs(target - lastRequestedTime) > 1e-6 {
            lastRequestedTime = target
            updateProgress(target)
            seek(to: CMTime(seconds: sourceStart + target, preferredTimescale: 600))
        }
    }

    /// Show the file frame at `sourceTime` (absolute time in the source file) —
    /// used while trimming when clip boundaries change dynamically.
    /// `displayOffset`/`displayTotal` control the timecode label (e.g. relative to timeline start).
    func showFrame(item: CanvasItem, sourceTime: Double, cursor: CGPoint, bounds: CGRect,
                   displayOffset offsetForLabel: Double = 0, displayTotal totalForLabel: Double = 0) {
        if itemID != item.id { attach(item); lastShownSource = -1 }
        sourceStart = item.sourceStart
        duration = item.duration
        displayOffset = offsetForLabel
        displayTotal = totalForLabel
        isActive = true
        if showsOverlay {
            lastBounds = bounds
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.isHidden = false
            layoutPinned(bounds: bounds)
            CATransaction.commit()
        }
        if abs(sourceTime - lastShownSource) > 1e-6 {
            lastShownSource = sourceTime
            lastRequestedTime = sourceTime - sourceStart
            updateProgress(sourceTime - sourceStart)
            seek(to: CMTime(seconds: sourceTime, preferredTimescale: 60000))
        }
    }

    /// Cursor left the clip. Viewport remains visible in place.
    func hide() {
        guard !isPlaying else { return }
        isActive = false
        if showsOverlay, lastBounds.width > 0 {
            ensureVisible(bounds: lastBounds)
        }
    }

    // MARK: - Playback

    /// Play a built clip sequence (see `SequenceBuilder`) with audio starting at `time`
    /// (relative to sequence start). `onTime` reports sequence time during playback.
    func playSequence(_ playerItem: AVPlayerItem, name: String, total: Double,
                      aspect: CGFloat, hasVideo: Bool, from time: Double) {
        stop()
        let reusingSameItem = (player.currentItem === playerItem)
        let wasSeeking = isSeeking || pendingSeek != nil
        let currentSec = player.currentTime().seconds
        let alreadyAtTarget = reusingSameItem && !wasSeeking
            && playerItem.status == .readyToPlay
            && currentSec.isFinite && abs(currentSec - time) <= 0.05
        let alreadySeekingToTarget = reusingSameItem && wasSeeking
            && abs(time - lastRequestedTime) <= 1e-3

        itemID = nil // subsequent hover will reattach its clip
        duration = total
        sourceStart = 0
        displayOffset = 0
        displayTotal = total
        self.aspect = aspect
        currentAspect = aspect
        currentName = name
        currentDuration = total
        playingHasVideo = hasVideo
        lastDisplayedTime = time

        if !reusingSameItem {
            isSeeking = false
            pendingSeek = nil
            playerItem.preferredForwardBufferDuration = 2
            observeStatus(of: playerItem)
            player.replaceCurrentItem(with: playerItem)
        }

        if !showsOverlay {
            setOverlayHidden(true)
        } else if lastBounds.width > 0 {
            ensureVisible(bounds: lastBounds)
        }
        isActive = true
        isPlaying = true
        player.isMuted = false
        lastRequestedTime = time
        updateProgress(time)

        if alreadyAtTarget {
            playAfterSeek = false
            player.playImmediately(atRate: 1.0)
        } else if alreadySeekingToTarget {
            // Keep the in-flight seek to this same target — start playback as soon as it finishes.
            playAfterSeek = true
            if !isSeeking { performSeek() }
        } else {
            playAfterSeek = true
            seek(to: CMTime(seconds: time, preferredTimescale: 60000))
        }
    }

    func updatePlaybackLayout(anchorRect: CGRect, bounds: CGRect) {
        guard isPlaying else { return }
        lastBounds = bounds
        if showsOverlay {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.isHidden = false
            layoutPinned(bounds: bounds)
            CATransaction.commit()
        } else {
            setOverlayHidden(true)
        }
    }

    func syncPreview() {
        guard currentName != nil else { return }
        onTime?(lastDisplayedTime, duration)
    }

    func stop() {
        guard isPlaying else { return }
        isPlaying = false
        playingHasVideo = false
        playAfterSeek = false
        player.pause()
        player.isMuted = true
        if showsOverlay, lastBounds.width > 0 {
            ensureVisible(bounds: lastBounds)
        }
    }


    private func setOverlayHidden(_ hidden: Bool) {
        guard layer.isHidden != hidden else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.isHidden = hidden
        CATransaction.commit()
    }

    private final class UncheckedPlayerItemBox: @unchecked Sendable {
        let item: AVPlayerItem
        init(_ item: AVPlayerItem) { self.item = item }
    }

    /// Unconditionally reset playback, seek state, metadata, and release the current `AVPlayerItem` off the main thread.
    private func resetPlayer() {
        isPlaying = false
        playingHasVideo = false
        playAfterSeek = false
        isActive = false
        player.pause()
        player.isMuted = true

        itemID = nil
        currentName = nil
        duration = 0
        currentDuration = 0
        sourceStart = 0
        isSeeking = false
        pendingSeek = nil
        lastRequestedTime = -1
        lastShownSource = -1
        lastDisplayedTime = 0
        labelOverride = nil
        displayOffset = 0
        displayTotal = 0

        statusObservation?.invalidate()
        statusObservation = nil

        let oldItem = player.currentItem
        oldItem?.cancelPendingSeeks()
        player.replaceCurrentItem(with: nil)

        if let oldItem {
            let box = UncheckedPlayerItemBox(oldItem)
            DispatchQueue.global(qos: .utility).async {
                // Only cancel disposable sequence compositions; never cancel a shared CanvasItem AVURLAsset,
                // as cancelLoading() permanently fails subsequent loadTracks calls with -11878.
                if box.item.asset is AVComposition {
                    box.item.asset.cancelLoading()
                }
                _ = box.item
            }
        }

        setSubtitle(nil)
        onTime?(0, 0)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let text = timeText(0)
        timeLabel.string = text
        timeLabel.frame.size.width = CGFloat(text.count) * 7.3 + 14
        barFill.frame = CGRect(x: 0, y: barBackground.frame.minY, width: 0, height: 3)
        CATransaction.commit()
        hide()
    }

    /// Detach whichever clip or sequence is currently loaded (segments may have changed after undo/redo or project switch).
    func detachAll() {
        resetPlayer()
    }

    /// Reset the player if the currently open clip was deleted.
    func detach(itemID id: UUID) {
        guard itemID == id else { return }
        resetPlayer()
    }

    /// Remove observers and release playback resources during teardown.
    func invalidate() {
        resetPlayer()
        if let obs = timeObserver {
            player.removeTimeObserver(obs)
            timeObserver = nil
        }
        if let obs = endObserver {
            NotificationCenter.default.removeObserver(obs)
            endObserver = nil
        }
    }

    // MARK: - Private

    private func attach(_ item: CanvasItem) {
        itemID = item.id
        duration = item.duration
        sourceStart = item.sourceStart
        aspect = item.aspect
        currentAspect = item.aspect
        currentDuration = item.duration
        currentName = item.name
        lastRequestedTime = -1
        lastDisplayedTime = 0
        isSeeking = false
        pendingSeek = nil

        let playerItem = AVPlayerItem(asset: item.asset)
        // Short forward buffer: no need to hold many seconds in memory.
        playerItem.preferredForwardBufferDuration = 2
        // End playback at the clip's end rather than the source file's end.
        playerItem.forwardPlaybackEndTime = CMTime(seconds: item.sourceStart + item.duration,
                                                   preferredTimescale: 600)
        observeStatus(of: playerItem)
        player.replaceCurrentItem(with: playerItem)
        onAttach?(item)
    }

    private func observeStatus(of playerItem: AVPlayerItem) {
        statusObservation = playerItem.observe(\.status, options: [.new]) { [weak self] item, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if item.status == .readyToPlay { self?.performSeek() }
                }
            }
        }
    }

    private func layoutPinned(bounds: CGRect) {
        let limitW = min(maxWidth, max(160, bounds.width - 24))
        let limitH = min(maxHeight, max(100, bounds.height - 64))
        var w = limitW
        var h = w / max(aspect, 0.01)
        if h > limitH { h = limitH; w = h * aspect }
        if w > limitW { w = limitW; h = w / max(aspect, 0.01) }
        w = w.rounded(); h = h.rounded()

        let defaultOrigin = CGPoint(x: max(12, bounds.width - w - 16), y: 44)
        let raw = pinnedOrigin ?? defaultOrigin
        let x = min(max(8, raw.x), max(8, bounds.width - w - 8))
        let y = min(max(8, raw.y), max(8, bounds.height - h - 8))
        pinnedOrigin = CGPoint(x: x.rounded(), y: y.rounded())

        layer.frame = CGRect(x: x.rounded(), y: y.rounded(), width: w, height: h)
        layer.shadowPath = CGPath(roundedRect: CGRect(x: 0, y: 0, width: w, height: h),
                                  cornerWidth: 8, cornerHeight: 8, transform: nil)
        content.frame = CGRect(x: 0, y: 0, width: w, height: h)
        videoLayer.frame = content.bounds
        barBackground.frame = CGRect(x: 0, y: h - 3, width: w, height: 3)

        let text = timeText(lastDisplayedTime)
        timeLabel.string = text
        let labelWidth = CGFloat(text.count) * 7.3 + 14
        timeLabel.frame = CGRect(x: 8, y: h - 3 - 8 - 19, width: labelWidth, height: 19)

        playPauseLayer.frame = CGRect(
            x: ((w - playPauseSize) / 2).rounded(),
            y: ((h - playPauseSize) / 2).rounded(),
            width: playPauseSize,
            height: playPauseSize
        )
        playPauseLayer.isHidden = !isHovered

        fullscreenLayer.frame = CGRect(
            x: w - 8 - fullscreenSize,
            y: h - 3 - 8 - fullscreenSize,
            width: fullscreenSize,
            height: fullscreenSize
        )
        let fsIconSize: CGFloat = 14
        fullscreenIcon.frame = CGRect(
            x: ((fullscreenSize - fsIconSize) / 2).rounded(),
            y: ((fullscreenSize - fsIconSize) / 2).rounded(),
            width: fsIconSize,
            height: fsIconSize
        )
        fullscreenLayer.isHidden = !isHovered

        layoutSubtitle()
        updateBar(time: lastDisplayedTime)
    }

    /// Local time within the clip.
    private var localTime: Double {
        let t = player.currentTime().seconds
        return t.isFinite ? t - sourceStart : 0
    }

    private var total: Double { displayTotal > 0 ? displayTotal : duration }

    private func timeText(_ t: Double) -> String {
        if let labelOverride { return labelOverride }
        let rate = ProjectSettings.shared.frameRate
        return "\(rate.timecode(displayOffset + t)) / \(rate.timecode(total))"
    }

    private func updateProgress(_ t: Double) {
        guard isActive else { return }
        lastDisplayedTime = t
        onTime?(t, duration)
        guard !layer.isHidden else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let text = timeText(t)
        timeLabel.string = text
        timeLabel.frame.size.width = CGFloat(text.count) * 7.3 + 14
        updateBar(time: t)
        CATransaction.commit()
    }

    private func updateBar(time: Double? = nil) {
        let t = displayOffset + (time ?? localTime)
        let f = total > 0 ? CGFloat(min(max(t / total, 0), 1)) : 0
        barFill.frame = CGRect(x: 0, y: barBackground.frame.minY,
                               width: barBackground.frame.width * f, height: 3)
    }

    /// Catch-up seek (Apple QA1820): while a seek is in flight, coalesce new requests
    /// by keeping only the latest target so scrubbing stays responsive.
    private func seek(to time: CMTime) {
        pendingSeek = time
        if !isSeeking { performSeek() }
    }

    private func performSeek() {
        guard let target = pendingSeek,
              let item = player.currentItem, item.status == .readyToPlay else { return }
        pendingSeek = nil
        isSeeking = true
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isSeeking = false
                    if self.pendingSeek != nil {
                        self.performSeek()
                    } else if self.playAfterSeek {
                        self.playAfterSeek = false
                        self.player.playImmediately(atRate: 1.0)
                    }
                }
            }
        }
    }
}
