import AppKit
import AVFoundation

/// Instant, zero-lag borderless Cinema Fullscreen playback window sharing `MiniPlayer.player`.
@MainActor
final class FullscreenPreviewWindow: NSWindow {
    private let videoView: FullscreenVideoView

    var onTogglePlayback: (() -> Void)? {
        get { videoView.onTogglePlayback }
        set { videoView.onTogglePlayback = newValue }
    }

    var onRequestExit: (() -> Void)? {
        get { videoView.onRequestExit }
        set { videoView.onRequestExit = newValue }
    }

    init(player: AVPlayer) {
        videoView = FullscreenVideoView(player: player)
        super.init(
            contentRect: .zero,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        backgroundColor = .black
        isOpaque = true
        hasShadow = false
        isReleasedWhenClosed = false
        appearance = NSAppearance(named: .darkAqua)
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        contentView = videoView
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    func present(on screen: NSScreen?) {
        let targetFrame = (screen ?? NSScreen.main)?.frame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        videoView.attachPlayer()
        setFrame(targetFrame, display: true)
        makeKeyAndOrderFront(nil)
        videoView.presentHUD()
    }

    override func orderOut(_ sender: Any?) {
        videoView.cancelAutoHide()
        videoView.detachPlayer()
        super.orderOut(sender)
    }

    override func close() {
        videoView.cancelAutoHide()
        videoView.detachPlayer()
        super.close()
    }

    func show(name: String?, time: Double, duration: Double, text: String? = nil) {
        videoView.update(name: name, time: time, duration: duration, text: text)
    }

    func setSubtitle(_ text: String?) {
        videoView.setSubtitle(text)
    }

    func setPlaying(_ playing: Bool) {
        videoView.setPlaying(playing)
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch event.keyCode {
        case 53: // Esc
            onRequestExit?()
        case 13 where flags.contains(.command): // Cmd+W
            if !event.isARepeat { onRequestExit?() }
        case 3 where flags.intersection([.command, .control, .option]).isEmpty: // F
            if !event.isARepeat { onRequestExit?() }
        case 3 where flags.contains(.command) && flags.contains(.shift): // Shift+Cmd+F
            if !event.isARepeat { onRequestExit?() }
        case 49: // Space
            if !event.isARepeat { onTogglePlayback?() }
        default:
            super.keyDown(with: event)
        }
    }
}

/// Full-bleed video layer + auto-hiding Cinema HUD + centered subtitles.
@MainActor
private final class FullscreenVideoView: NSView {
    var onTogglePlayback: (() -> Void)?
    var onRequestExit: (() -> Void)?

    private weak var sharedPlayer: AVPlayer?
    private let playerLayer: AVPlayerLayer
    private let hudLayer = CALayer()
    private let titleLabel = CATextLayer()
    private let playPauseLayer = CALayer()
    private let playPauseIcon = CALayer()
    private let barBackground = CALayer()
    private let barFill = CALayer()
    private let timeLabel = CATextLayer()
    private let exitLayer = CALayer()
    private let exitIcon = CALayer()
    private let subtitleBackground = CALayer()
    private let subtitleLabel = CATextLayer()

    private let playPauseSize: CGFloat = 68
    private let exitSize: CGFloat = 36
    private let barHeight: CGFloat = 4

    private var isPlaying = false
    private var hudVisible = true
    private var currentName: String?
    private var currentSubtitle: String?
    private var fraction: CGFloat = 0
    private var lastMousePoint: CGPoint?
    private var trackingArea: NSTrackingArea?
    private var hideTimer: Timer?

    override var isFlipped: Bool { true }

    init(player: AVPlayer) {
        sharedPlayer = player
        playerLayer = AVPlayerLayer(player: nil)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor

        playerLayer.videoGravity = .resizeAspect
        playerLayer.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(playerLayer)

        // Subtitles live outside `hudLayer` so they stay visible when HUD auto-hides.
        subtitleBackground.backgroundColor = NSColor(white: 0, alpha: 0.75).cgColor
        subtitleBackground.cornerRadius = 8
        subtitleBackground.isHidden = true
        subtitleLabel.fontSize = 24
        subtitleLabel.font = NSFont.systemFont(ofSize: 24, weight: .medium)
        subtitleLabel.foregroundColor = NSColor.white.cgColor
        subtitleLabel.alignmentMode = .center
        subtitleLabel.isWrapped = true
        subtitleLabel.truncationMode = .end
        subtitleBackground.addSublayer(subtitleLabel)
        layer?.addSublayer(subtitleBackground)

        // Hover HUD container
        layer?.addSublayer(hudLayer)

        titleLabel.fontSize = 14
        titleLabel.font = NSFont.systemFont(ofSize: 14, weight: .medium)
        titleLabel.foregroundColor = NSColor.white.cgColor
        titleLabel.backgroundColor = NSColor(white: 0, alpha: 0.55).cgColor
        titleLabel.cornerRadius = 6
        titleLabel.alignmentMode = .center
        titleLabel.truncationMode = .end
        titleLabel.isHidden = true
        hudLayer.addSublayer(titleLabel)

        playPauseLayer.backgroundColor = NSColor(white: 0, alpha: 0.58).cgColor
        playPauseLayer.borderWidth = 1
        playPauseLayer.borderColor = NSColor(white: 1, alpha: 0.24).cgColor
        playPauseLayer.cornerRadius = playPauseSize / 2
        playPauseIcon.contentsGravity = .resizeAspect
        playPauseLayer.addSublayer(playPauseIcon)
        hudLayer.addSublayer(playPauseLayer)

        barBackground.backgroundColor = NSColor(white: 1, alpha: 0.2).cgColor
        barFill.backgroundColor = NSColor(calibratedRed: 0.05, green: 0.6, blue: 1, alpha: 1).cgColor
        hudLayer.addSublayer(barBackground)
        hudLayer.addSublayer(barFill)

        timeLabel.fontSize = 14
        timeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 14, weight: .medium)
        timeLabel.foregroundColor = NSColor.white.cgColor
        timeLabel.backgroundColor = NSColor(white: 0, alpha: 0.6).cgColor
        timeLabel.cornerRadius = 6
        timeLabel.alignmentMode = .center
        timeLabel.isHidden = true
        hudLayer.addSublayer(timeLabel)

        exitLayer.backgroundColor = NSColor(white: 0, alpha: 0.6).cgColor
        exitLayer.borderWidth = 1
        exitLayer.borderColor = NSColor(white: 1, alpha: 0.22).cgColor
        exitLayer.cornerRadius = 8
        let exitCfg = NSImage.SymbolConfiguration(pointSize: 16, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(hierarchicalColor: .white))
        exitIcon.contents = NSImage(
            systemSymbolName: "arrow.down.right.and.arrow.up.left",
            accessibilityDescription: "Exit Fullscreen Preview"
        )?.withSymbolConfiguration(exitCfg)
        exitIcon.contentsGravity = .resizeAspect
        exitLayer.addSublayer(exitIcon)
        hudLayer.addSublayer(exitLayer)

        let noAnim: [String: CAAction] = [
            "position": NSNull(),
            "bounds": NSNull(),
            "contents": NSNull(),
            "hidden": NSNull(),
            "frame": NSNull(),
            "opacity": NSNull(),
        ]
        for l in [playerLayer, hudLayer, titleLabel, playPauseLayer, playPauseIcon,
                  barBackground, barFill, timeLabel, exitLayer, exitIcon,
                  subtitleBackground, subtitleLabel] as [CALayer] {
            l.actions = noAnim
        }

        updatePlayPauseIcon()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let s = window?.backingScaleFactor ?? 2
        playerLayer.contentsScale = s
        titleLabel.contentsScale = s
        playPauseIcon.contentsScale = s
        timeLabel.contentsScale = s
        exitIcon.contentsScale = s
        subtitleLabel.contentsScale = s
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        hudLayer.frame = bounds

        playPauseLayer.frame = CGRect(
            x: ((w - playPauseSize) / 2).rounded(),
            y: ((h - playPauseSize) / 2).rounded(),
            width: playPauseSize,
            height: playPauseSize
        )
        layoutPlayPauseIcon()

        barBackground.frame = CGRect(x: 0, y: h - barHeight, width: w, height: barHeight)
        barFill.frame = CGRect(x: 0, y: h - barHeight, width: w * fraction, height: barHeight)

        let bottomControlY = h - barHeight - 16 - exitSize
        exitLayer.frame = CGRect(
            x: w - 16 - exitSize,
            y: bottomControlY,
            width: exitSize,
            height: exitSize
        )
        let exitIconSize: CGFloat = 18
        exitIcon.frame = CGRect(
            x: ((exitSize - exitIconSize) / 2).rounded(),
            y: ((exitSize - exitIconSize) / 2).rounded(),
            width: exitIconSize,
            height: exitIconSize
        )

        let timeH: CGFloat = 26
        let timeY = bottomControlY + ((exitSize - timeH) / 2).rounded()
        timeLabel.frame.origin = CGPoint(x: 16, y: timeY)
        timeLabel.frame.size.height = timeH

        layoutTitle()
        layoutSubtitle()
        CATransaction.commit()
    }

    func attachPlayer() {
        if playerLayer.player !== sharedPlayer {
            playerLayer.player = sharedPlayer
        }
    }

    func detachPlayer() {
        if playerLayer.player != nil {
            playerLayer.player = nil
        }
    }

    func presentHUD() {
        setHUDVisible(true)
        scheduleAutoHideIfNeeded()
    }

    func cancelAutoHide() {
        hideTimer?.invalidate()
        hideTimer = nil
    }

    func setPlaying(_ playing: Bool) {
        isPlaying = playing
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        updatePlayPauseIcon()
        CATransaction.commit()
        if playing {
            scheduleAutoHideIfNeeded()
        } else {
            cancelAutoHide()
            setHUDVisible(true)
        }
    }

    func update(name: String?, time: Double, duration: Double, text custom: String? = nil) {
        currentName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        if duration <= 0, custom == nil {
            fraction = 0
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            timeLabel.isHidden = true
            timeLabel.string = ""
            barFill.frame = CGRect(x: 0, y: bounds.height - barHeight, width: 0, height: barHeight)
            layoutTitle()
            CATransaction.commit()
            return
        }
        let rate = ProjectSettings.shared.frameRate
        let text = custom ?? "\(rate.timecode(time)) / \(rate.timecode(duration))"
        fraction = duration > 0 ? CGFloat(min(max(time / duration, 0), 1)) : 0

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let timeH: CGFloat = 26
        let bottomControlY = bounds.height - barHeight - 16 - exitSize
        let timeY = bottomControlY + ((exitSize - timeH) / 2).rounded()
        timeLabel.isHidden = false
        timeLabel.string = text
        timeLabel.frame = CGRect(
            x: 16,
            y: timeY,
            width: CGFloat(text.count) * 8.6 + 20,
            height: timeH
        )
        barFill.frame = CGRect(x: 0, y: bounds.height - barHeight, width: bounds.width * fraction, height: barHeight)
        layoutTitle()
        CATransaction.commit()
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

    // MARK: - Mouse

    override func mouseEntered(with event: NSEvent) {
        lastMousePoint = convert(event.locationInWindow, from: nil)
        setHUDVisible(true)
        scheduleAutoHideIfNeeded()
    }

    override func mouseMoved(with event: NSEvent) {
        lastMousePoint = convert(event.locationInWindow, from: nil)
        setHUDVisible(true)
        scheduleAutoHideIfNeeded()
    }

    override func mouseExited(with event: NSEvent) {
        lastMousePoint = nil
        scheduleAutoHideIfNeeded()
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        lastMousePoint = p
        if !hudLayer.isHidden && exitLayer.frame.insetBy(dx: -4, dy: -4).contains(p) {
            onRequestExit?()
            return
        }
        if event.clickCount == 2 {
            onRequestExit?()
            return
        }
        setHUDVisible(true)
        onTogglePlayback?()
    }

    // MARK: - Private

    private func isHoveringInteractiveButton() -> Bool {
        guard let p = lastMousePoint else { return false }
        return playPauseLayer.frame.contains(p) || exitLayer.frame.insetBy(dx: -4, dy: -4).contains(p)
    }

    private func setHUDVisible(_ visible: Bool) {
        guard hudVisible != visible else { return }
        hudVisible = visible
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hudLayer.isHidden = !visible
        CATransaction.commit()
    }

    private func scheduleAutoHideIfNeeded() {
        cancelAutoHide()
        guard isPlaying, !isHoveringInteractiveButton() else { return }
        hideTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isPlaying, !self.isHoveringInteractiveButton() else { return }
                self.setHUDVisible(false)
            }
        }
    }

    private func updatePlayPauseIcon() {
        let name = isPlaying ? "pause.fill" : "play.fill"
        let cfg = NSImage.SymbolConfiguration(pointSize: 28, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(hierarchicalColor: .white))
        if let img = NSImage(systemSymbolName: name, accessibilityDescription: isPlaying ? "Pause" : "Play")?
            .withSymbolConfiguration(cfg) {
            playPauseIcon.contents = img
        }
        layoutPlayPauseIcon()
    }

    private func layoutPlayPauseIcon() {
        let iconSize: CGFloat = 28
        let offsetX: CGFloat = isPlaying ? 0 : 2
        playPauseIcon.frame = CGRect(
            x: ((playPauseSize - iconSize) / 2).rounded() + offsetX,
            y: ((playPauseSize - iconSize) / 2).rounded(),
            width: iconSize,
            height: iconSize
        )
    }

    private func layoutTitle() {
        guard let name = currentName, !name.isEmpty, bounds.width > 80 else {
            titleLabel.isHidden = true
            return
        }
        let font = NSFont.systemFont(ofSize: 14, weight: .medium)
        let maxW = max(120, bounds.width * 0.5)
        let measured = (name as NSString).size(withAttributes: [.font: font])
        let pillW = min(ceil(measured.width) + 22, maxW)
        titleLabel.isHidden = false
        titleLabel.string = name
        titleLabel.frame = CGRect(x: 16, y: 16, width: pillW, height: 26)
    }

    private func layoutSubtitle() {
        let w = bounds.width
        let h = bounds.height
        guard ProjectSettings.shared.showSubtitles,
              let text = currentSubtitle, !text.isEmpty, w > 80, h > 80 else {
            subtitleBackground.isHidden = true
            return
        }
        let font = NSFont.systemFont(ofSize: 24, weight: .medium)
        let padX: CGFloat = 18
        let padY: CGFloat = 10
        let maxTextW = max(120, w * 0.78 - padX * 2)
        let measured = (text as NSString).boundingRect(
            with: CGSize(width: maxTextW, height: max(60, h * 0.35)),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        )
        let textW = ceil(min(measured.width, maxTextW))
        let textH = ceil(measured.height)
        let boxW = textW + padX * 2
        let boxH = textH + padY * 2
        let boxX = ((w - boxW) / 2).rounded()
        let boxY = max(16, h - barHeight - 16 - exitSize - 18 - boxH).rounded()

        subtitleBackground.isHidden = false
        subtitleBackground.frame = CGRect(x: boxX, y: boxY, width: boxW, height: boxH)
        subtitleLabel.string = text
        subtitleLabel.frame = CGRect(x: padX, y: padY, width: textW, height: textH)
    }
}
