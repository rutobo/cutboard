import AppKit
import AVFoundation

/// Floating preview window: displays the frame under the cursor on the canvas.
/// Can be dragged from anywhere and resized — window aspect ratio always matches
/// the current clip (`contentAspectRatio`).
/// Never becomes key window so the canvas retains hover tracking.
@MainActor
final class PreviewPanel: NSPanel {
    private let videoView: PreviewVideoView
    private var aspect: CGFloat = 0

    var onRequestFullscreen: (() -> Void)? {
        get { videoView.onRequestFullscreen }
        set { videoView.onRequestFullscreen = newValue }
    }

    init(player: AVPlayer) {
        videoView = PreviewVideoView(player: player)
        super.init(contentRect: NSRect(x: 0, y: 0, width: 480, height: 270),
                   styleMask: [.titled, .closable, .resizable, .utilityWindow,
                               .fullSizeContentView, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        title = "Preview"
        titlebarAppearsTransparent = true
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isMovableByWindowBackground = true
        appearance = NSAppearance(named: .darkAqua)
        backgroundColor = .black
        minSize = NSSize(width: 160, height: 90)
        contentView = videoView
        setAspect(16.0 / 9.0)
        if !setFrameUsingName("CutboardPreview") { center() }
        setFrameAutosaveName("CutboardPreview")
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func orderFront(_ sender: Any?) {
        videoView.attachPlayer()
        super.orderFront(sender)
    }

    override func makeKeyAndOrderFront(_ sender: Any?) {
        videoView.attachPlayer()
        super.makeKeyAndOrderFront(sender)
    }

    override func orderOut(_ sender: Any?) {
        videoView.detachPlayer()
        super.orderOut(sender)
    }

    override func close() {
        videoView.detachPlayer()
        super.close()
    }

    /// Match aspect ratio to the clip while preserving window width.
    func setAspect(_ a: CGFloat) {
        guard a > 0, abs(a - aspect) > 0.001 else { return }
        aspect = a
        contentAspectRatio = NSSize(width: a * 1000, height: 1000)
        let w = contentRect(forFrameRect: frame).width
        let oldTop = frame.maxY
        setContentSize(NSSize(width: w, height: (w / a).rounded()))
        setFrameTopLeftPoint(NSPoint(x: frame.minX, y: oldTop)) // grow downward, keep top edge fixed
    }

    /// - Parameter text: custom label replacing the timecode (e.g. while trimming).
    func show(name: String?, time: Double, duration: Double, text: String? = nil) {
        title = name ?? "Preview"
        videoView.update(time: time, duration: duration, text: text)
    }

    func setSubtitle(_ text: String?) {
        videoView.setSubtitle(text)
    }
}

/// Video + timecode + progress bar + subtitles.
@MainActor
private final class PreviewVideoView: NSView {
    var onRequestFullscreen: (() -> Void)?

    private weak var sharedPlayer: AVPlayer?
    private let playerLayer: AVPlayerLayer
    private let timeLabel = CATextLayer()
    private let barBackground = CALayer()
    private let barFill = CALayer()
    private let fullscreenLayer = CALayer()
    private let fullscreenIcon = CALayer()
    private let fullscreenSize: CGFloat = 26
    private let subtitleBackground = CALayer()
    private let subtitleLabel = CATextLayer()
    private var currentSubtitle: String?
    private var fraction: CGFloat = 0
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(player: AVPlayer) {
        sharedPlayer = player
        playerLayer = AVPlayerLayer(player: nil)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor

        playerLayer.videoGravity = .resizeAspect
        layer?.addSublayer(playerLayer)

        barBackground.backgroundColor = NSColor(white: 1, alpha: 0.2).cgColor
        barFill.backgroundColor = NSColor(calibratedRed: 0.05, green: 0.6, blue: 1, alpha: 1).cgColor
        layer?.addSublayer(barBackground)
        layer?.addSublayer(barFill)

        timeLabel.fontSize = 12
        timeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        timeLabel.foregroundColor = NSColor.white.cgColor
        timeLabel.backgroundColor = NSColor(white: 0, alpha: 0.55).cgColor
        timeLabel.cornerRadius = 4
        timeLabel.alignmentMode = .center
        timeLabel.isHidden = true
        layer?.addSublayer(timeLabel)

        subtitleBackground.backgroundColor = NSColor(white: 0, alpha: 0.72).cgColor
        subtitleBackground.cornerRadius = 6
        subtitleBackground.isHidden = true
        subtitleLabel.fontSize = 15
        subtitleLabel.font = NSFont.systemFont(ofSize: 15, weight: .medium)
        subtitleLabel.foregroundColor = NSColor.white.cgColor
        subtitleLabel.alignmentMode = .center
        subtitleLabel.isWrapped = true
        subtitleLabel.truncationMode = .end
        subtitleBackground.addSublayer(subtitleLabel)
        layer?.addSublayer(subtitleBackground)

        fullscreenLayer.backgroundColor = NSColor(white: 0, alpha: 0.58).cgColor
        fullscreenLayer.borderWidth = 1
        fullscreenLayer.borderColor = NSColor(white: 1, alpha: 0.24).cgColor
        fullscreenLayer.cornerRadius = 6
        fullscreenLayer.isHidden = true
        let fsCfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(hierarchicalColor: .white))
        fullscreenIcon.contents = NSImage(
            systemSymbolName: "arrow.up.left.and.arrow.down.right",
            accessibilityDescription: "Fullscreen Preview"
        )?.withSymbolConfiguration(fsCfg)
        fullscreenIcon.contentsGravity = .resizeAspect
        fullscreenLayer.addSublayer(fullscreenIcon)
        layer?.addSublayer(fullscreenLayer)

        for l in [playerLayer, timeLabel, barBackground, barFill,
                  fullscreenLayer, fullscreenIcon, subtitleBackground, subtitleLabel] as [CALayer] {
            l.actions = ["position": NSNull(), "bounds": NSNull(), "contents": NSNull(), "hidden": NSNull(), "frame": NSNull()]
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let s = window?.backingScaleFactor ?? 2
        playerLayer.contentsScale = s
        timeLabel.contentsScale = s
        subtitleLabel.contentsScale = s
        fullscreenIcon.contentsScale = s
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        setHovered(true)
    }

    override func mouseMoved(with event: NSEvent) {
        setHovered(true)
    }

    override func mouseExited(with event: NSEvent) {
        setHovered(false)
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if !fullscreenLayer.isHidden && fullscreenLayer.frame.insetBy(dx: -4, dy: -4).contains(p) {
            onRequestFullscreen?()
            return
        }
        window?.performDrag(with: event)
    }

    private func setHovered(_ hovered: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fullscreenLayer.isHidden = !hovered
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        barBackground.frame = CGRect(x: 0, y: bounds.height - 3, width: bounds.width, height: 3)
        barFill.frame = CGRect(x: 0, y: bounds.height - 3, width: bounds.width * fraction, height: 3)
        timeLabel.frame.origin = CGPoint(x: 8, y: bounds.height - 3 - 8 - 19)
        fullscreenLayer.frame = CGRect(
            x: bounds.width - 8 - fullscreenSize,
            y: bounds.height - 3 - 8 - fullscreenSize,
            width: fullscreenSize,
            height: fullscreenSize
        )
        let iconSize: CGFloat = 14
        fullscreenIcon.frame = CGRect(
            x: ((fullscreenSize - iconSize) / 2).rounded(),
            y: ((fullscreenSize - iconSize) / 2).rounded(),
            width: iconSize,
            height: iconSize
        )
        fullscreenLayer.isHidden = !isHovered
        layoutSubtitle()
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

    private func layoutSubtitle() {
        let w = bounds.width
        let h = bounds.height
        guard ProjectSettings.shared.showSubtitles,
              let text = currentSubtitle, !text.isEmpty, w > 40, h > 40 else {
            subtitleBackground.isHidden = true
            return
        }
        let font = NSFont.systemFont(ofSize: 15, weight: .medium)
        let padX: CGFloat = 10
        let padY: CGFloat = 5
        let maxTextW = max(60, w - 28 - padX * 2)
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

    func update(time: Double, duration: Double, text custom: String? = nil) {
        if duration <= 0, custom == nil {
            fraction = 0
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            timeLabel.isHidden = true
            timeLabel.string = ""
            barFill.frame = CGRect(x: 0, y: bounds.height - 3, width: 0, height: 3)
            CATransaction.commit()
            return
        }
        let rate = ProjectSettings.shared.frameRate
        let text = custom ?? "\(rate.timecode(time)) / \(rate.timecode(duration))"
        fraction = duration > 0 ? CGFloat(min(max(time / duration, 0), 1)) : 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        timeLabel.isHidden = false
        timeLabel.string = text
        timeLabel.frame = CGRect(x: 8, y: bounds.height - 3 - 8 - 19,
                                 width: CGFloat(text.count) * 7.3 + 14, height: 19)
        barFill.frame = CGRect(x: 0, y: bounds.height - 3, width: bounds.width * fraction, height: 3)
        CATransaction.commit()
    }
}
