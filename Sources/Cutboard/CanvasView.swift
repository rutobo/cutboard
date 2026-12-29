import AppKit
import AVFoundation
import UniformTypeIdentifiers

/// Бесконечный канвас в духе Figma.
///
/// Координаты: «мир» (где лежат клипы) и «экран» (точки вида, y вниз).
///     screen = world * scale + offset
/// Весь контент живёт в `worldLayer`, камера — это один `sublayerTransform`,
/// поэтому зум/пан не зависят от количества объектов.
/// UI, который не должен масштабироваться (подписи, рамки выделения, мини-плеер),
/// лежит в `overlayLayer` в экранных координатах.
@MainActor
final class CanvasView: NSView {

    // MARK: Camera

    private(set) var scale: CGFloat = 1
    private(set) var offset: CGPoint = .zero
    private let minScale: CGFloat = 0.02
    private let maxScale: CGFloat = 64

    // MARK: Content

    private var items: [CanvasItem] = []
    private var selection: Set<UUID> = []
    private var hoveredID: UUID?

    private let worldLayer = CALayer()
    private let overlayLayer = CALayer()
    private var labels: [UUID: CATextLayer] = [:]
    private let selectionOutline = CAShapeLayer()
    private let hoverOutline = CAShapeLayer()
    private let zoomBadge = CATextLayer()
    private let hintLayer = CATextLayer()
    private let dropHighlight = CALayer()
    /// Вертикальная линия, показывающая, к краю какого клипа мы прилипли.
    private let snapGuide = CAShapeLayer()
    /// Радиус «магнита» к краям других клипов, в экранных точках.
    private let clipSnapDistance: CGFloat = 10
    private var infoPopover: NSPopover?
    private var previewPanel: PreviewPanel?
    private var currentProjectURL: URL?

    /// Закреплённая жёлтая линия (плейхед): клип и время в нём.
    private var playhead: (itemID: UUID, time: Double)?
    private let playheadLine = CALayer()
    private let hoverLine = CALayer()
    /// Пробел зажимали, чтобы двигать канвас, — тогда отпускание не запускает воспроизведение.
    private var spaceUsedForPan = false
    /// Цепочка, которая сейчас играет, и задача сборки композиции.
    private var playingChain: [CanvasItem] = []
    /// Левый край (мир) начала играющей композиции — от него идёт время воспроизведения.
    private var playingOriginX: CGFloat = 0
    private var playbackTask: Task<Void, Never>?
    private var warmSequenceTask: Task<Void, Never>?
    private struct SequenceClipKey: Equatable {
        let id: UUID
        let start: Double
        let order: CGFloat
        let sourceStart: Double
        let duration: Double
        let audioZero: Double?
        let audioStart: Double?
        let audioEnd: Double?
        let fps: Double
    }
    private struct CachedSequence {
        let key: [SequenceClipKey]
        let result: SequenceBuilder.Result
    }
    /// Кэш одной текущей композиции, чтобы повторный Play/Pause и прыжки по шкале
    /// работали мгновенно без пересборки `AVMutableComposition`.
    private var cachedSequence: CachedSequence?
    private let miniPlayer = MiniPlayer()

    // MARK: Interaction

    private enum Drag {
        case none
        case pan(last: CGPoint)
        case move(startWorld: CGPoint, origins: [UUID: CGPoint])
        case resize(itemID: UUID, edge: Edge)
        /// Подрезка за левый/правый край (как в классических монтажках).
        case trim(TrimState)
        /// Рамка выделения от точки `start` (экран); `base` — что было выделено до неё (Shift).
        /// `limit` — выделять только эти клипы (рамка внутри открытой группы).
        case marquee(start: CGPoint, base: Set<UUID>, limit: Set<UUID>?)
        /// Перетаскивание зафиксированного вьюпорта превью.
        case miniPlayer(offset: CGSize)
        /// Перетаскивание плейхеда по чёрной шкале timeline.
        case scrubRuler(TimelineRuler)
    }

    /// Группа клипов («зона»): двигается и выделяется целиком.
    private struct CanvasGroup: Equatable {
        let id = UUID()
        var name: String
        var members: Set<UUID>
        var colorIndex = 0
    }
    private var groups: [CanvasGroup] = []
    private var groupCounter = 0

    // MARK: Undo state

    private struct ItemState: Equatable {
        let id: UUID
        let frame: CGRect
        let sourceStart: Double
        let duration: Double
        /// Клип ещё грузился — длительность и ширину не восстанавливаем, их задаст загрузка.
        let ready: Bool
        /// Название блока Timeline (у клипов пусто).
        let title: String
        /// Звук клипа (отделён, подставлен, свой).
        let audio: LinkedAudio?
    }
    private struct Snapshot: Equatable {
        let items: [ItemState]
        let groups: [CanvasGroup]
        let groupCounter: Int
    }
    /// Все когда-либо созданные клипы: удалённый клип возвращается тем же объектом
    /// (с его слоями и загруженными кадрами).
    private var registry: [UUID: CanvasItem] = [:]
    /// Состояние до начала перетаскивания (перемещение, высота, подрезка).
    private var dragSnapshot: (snapshot: Snapshot, name: String)?
    /// Открытая для редактирования группа (двойной клик). Только внутри неё клипы
    /// можно выделять по одному, двигать по отдельности, тянуть по высоте и резать.
    private var editingGroupID: UUID?
    private var groupHeaders: [UUID: GroupHeader] = [:]
    private let editingOutline = CAShapeLayer()
    private let marqueeLayer = CAShapeLayer()
    /// Раскладка по вертикали над клипом (экранные точки), сверху вниз: шкала, заголовок группы, клип.
    private let rulerHeight: CGFloat = 18
    private let rulerGap: CGFloat = 3
    private let groupHeaderHeight: CGFloat = 20
    private let groupHeaderGap: CGFloat = 4
    /// Предел, до которого растёт шкала дорожки timeline при отдалении.
    /// Предел, до которого растёт шкала дорожки timeline при отдалении: 3 секунды сетки по вертикали.
    private let timelineRulerMaxSeconds: CGFloat = 3
    /// Отступ рамки группы от её клипов, в экранных точках.
    private let groupPadding: CGFloat = 16
    private enum Edge {
        case top, bottom, left, right
        var isTrim: Bool { self == .left || self == .right }
    }
    /// Состояние клипа на момент начала подрезки и пределы, куда можно тянуть.
    private struct TrimState {
        let itemID: UUID
        let edge: Edge
        let sourceStart: Double
        let duration: Double
        let minX: CGFloat
        /// Конец соседнего клипа слева / начало соседа справа на той же дорожке.
        let prevLimit: CGFloat
        let nextLimit: CGFloat
    }
    /// Край клипа под курсором — за него можно тянуть высоту.
    private var hoveredEdge: (id: UUID, edge: Edge)?
    /// Насколько близко к краю (в экранных точках) включается растягивание.
    private let edgeTolerance: CGFloat = 5
    private var drag: Drag = .none
    private var spaceHeld = false
    private var lastMouse: CGPoint?
    private var didInitialCenter = false

    private let accent = NSColor(calibratedRed: 0.05, green: 0.6, blue: 1, alpha: 1)
    /// Один радиус скругления для всех объектов — клипов, блока Timeline, рамок, плашек.
    /// Задан в экранных точках, поэтому при зуме не меняется (как в Figma).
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

        miniPlayer.onAttach = { [weak self] item in
            self?.previewPanel?.setAspect(item.aspect)
        }
        miniPlayer.onTime = { [weak self] time, duration in
            guard let self else { return }
            // Во время игры time — время композиции: находим верхний клип в этот момент и место в нём.
            if miniPlayer.isPlaying, let (item, local) = locate(compositionTime: time) {
                playhead = (item.id, local)
                updatePlayheadLines()
                refreshActiveSubtitle(item: item, localTime: local)
            } else {
                refreshActiveSubtitle()
            }
            guard let panel = previewPanel, panel.isVisible else { return }
            let total = miniPlayer.displayTotal > 0 ? miniPlayer.displayTotal : duration
            panel.show(name: miniPlayer.currentName, time: miniPlayer.displayOffset + time, duration: total,
                       text: miniPlayer.labelOverride)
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
        overlayLayer.addSublayer(hoverOutline)
        overlayLayer.addSublayer(selectionOutline)
        snapGuide.strokeColor = NSColor.systemPink.cgColor
        snapGuide.lineWidth = 1
        snapGuide.isHidden = true
        snapGuide.actions = ["path": NSNull(), "hidden": NSNull()]
        overlayLayer.addSublayer(snapGuide)

        // Пунктир вокруг клипов группы, открытой для редактирования (нейтральный, не синий).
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

        hintLayer.string = "Перетащите видео или аудио сюда или вставьте ⌘V"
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

        overlayLayer.addSublayer(miniPlayer.layer) // всегда поверх всего

        for l in [worldLayer, overlayLayer, zoomBadge, hintLayer, dropHighlight] {
            l.actions = ["position": NSNull(), "bounds": NSNull(), "sublayerTransform": NSNull(),
                         "hidden": NSNull(), "contents": NSNull()]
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
    }

    /// Точечная сетка — это шкала времени: соседние точки отстоят ровно на одну секунду
    /// (`Timeline.secondWidth` мировых единиц) и привязаны к миру, а не к экрану.
    /// При сильном отдалении точки плавно гаснут, чтобы не слиться в сплошной фон.
    override func draw(_ dirtyRect: NSRect) {
        background.setFill()
        dirtyRect.fill()

        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        drawDots(in: ctx, dirtyRect: dirtyRect)
        // Шкалы — даже когда точки уже не видны: шкала timeline нужна и при сильном отдалении.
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

    /// Клипы, у которых сейчас показывается шкала: под курсором, играющие
    /// и те, которые двигают / тянут за край. Шкала целой цепочки — если в ней есть такой клип.
    private func rulerActiveIDs() -> Set<UUID> {
        var ids = Set(playingChain.map(\.id))
        if let id = hoveredID { ids.insert(id) }
        switch drag {
        case .move(_, let origins): ids.formUnion(origins.keys)
        case .resize(let id, _): ids.insert(id)
        case .trim(let st): ids.insert(st.itemID)
        default: break
        }
        return ids
    }

    /// Мини-шкала времени под клипом — только при наведении и во время воспроизведения.
    /// Рисуется в экранных координатах
    /// (чёткие линии и текст при любом зуме) и только для видимой части клипа.
    /// Секунды подписываются с шагом, который помещается по ширине;
    /// при достаточном приближении появляются деления по кадрам проекта.
    /// Шкала дорожки, прикреплённой к блоку Timeline: видна всегда, время 0 — правый край блока.
    private struct TimelineRuler {
        let clips: [CanvasItem]
        let rect: CGRect      // экранные координаты
        let duration: Double
        /// Во сколько раз шкала выше обычной (растёт при отдалении).
        let k: CGFloat
    }

    /// Высота шкалы timeline: обычная при 100% и ближе, при отдалении растёт до предела.
    private var timelineRulerHeight: CGFloat {
        min(max(rulerHeight, rulerHeight / scale), timelineRulerMaxSeconds * Timeline.secondWidth * scale)
    }

    /// Шкала дорожки timeline — над самым верхним клипом дорожки, а верх блока тянется
    /// вровень с её верхом (см. `syncTimelineBlocks`).
    private func timelineRulers() -> [TimelineRuler] {
        let h = timelineRulerHeight
        var result: [TimelineRuler] = []
        for block in items where block.isTimeline {
            let x0 = block.frame.maxX
            let clips = attachedClips(to: block).filter { $0.frame.maxX > x0 + 0.01 }
            guard let endX = clips.map(\.frame.maxX).max(), let clipsTop = clips.map(\.frame.minY).min() else { continue }
            let bottom = clipsTop * scale + offset.y - 2
            let left = x0 * scale + offset.x, right = endX * scale + offset.x
            result.append(TimelineRuler(clips: clips, rect: CGRect(x: left, y: bottom - h, width: right - left, height: h),
                                        duration: Double((endX - x0) / Timeline.secondWidth), k: h / rulerHeight))
        }
        return result
    }

    /// Подогнать блоки Timeline под прикреплённые дорожки: рамка — от верха самого верхнего клипа
    /// до низа самого нижнего, а сверху блок визуально продолжается на высоту шкалы (в экранных точках),
    /// поэтому его верх всегда вровень со шкалой. Пустой блок возвращается к обычной высоте.
    private func syncTimelineBlocks() {
        let rulerBand = (timelineRulerHeight + 2) / scale
        for block in items where block.isTimeline {
            let clips = attachedClips(to: block).filter { $0.frame.maxX > block.frame.maxX + 0.01 }
            guard let top = clips.map(\.frame.minY).min(), let bottom = clips.map(\.frame.maxY).max() else {
                block.visualTopExtension = 0
                if block.timelineAutoSized {
                    block.timelineAutoSized = false
                    block.frame.size.height = CanvasItem.timelineSize.height
                }
                continue
            }
            let target = CGRect(x: block.frame.minX, y: top, width: block.frame.width, height: bottom - top)
            if block.frame != target { block.frame = target }
            block.timelineAutoSized = true
            block.visualTopExtension = rulerBand
        }
    }

    /// Часть блока, к которой прилипают клипы (без визуального продолжения под шкалу).
    private func timelineContentRect(_ block: CanvasItem) -> CGRect { block.frame }

    /// Мини-шкалы времени над клипами. Рисуются в экранных координатах (чёткие при любом зуме),
    /// только для видимой части. Какие шкалы видны:
    /// - дорожки, прикреплённые к блоку Timeline, — всегда (при отдалении шкала выше);
    /// - общая шкала открытой для редактирования группы — всё время редактирования;
    /// - цепочки клипов встык — при наведении, воспроизведении, перетаскивании.
    private func drawRulers(in ctx: CGContext, dirtyRect: NSRect) {
        let secondPx = Timeline.secondWidth * scale
        let rate = ProjectSettings.shared.frameRate
        let framePx = secondPx / CGFloat(rate.fps)

        struct Spec { let ruler: CGRect; let originX: CGFloat; let duration: Double; let k: CGFloat }
        var specs: [Spec] = []

        let timeline = timelineRulers()
        let attachedIDs = Set(timeline.flatMap { $0.clips.map(\.id) })
        for tl in timeline {
            specs.append(Spec(ruler: tl.rect, originX: tl.rect.minX, duration: tl.duration, k: tl.k))
        }

        // Шкалы обычных клипов — только пока секунда на экране не меньше 8 точек.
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
            for chain in clipChains() where chain.contains(where: { active.contains($0.id) }) {
                // У дорожки timeline своя постоянная шкала, у открытой группы — общая.
                if chain.contains(where: { attachedIDs.contains($0.id) }) { continue }
                if let g = editingGroup, chain.contains(where: { g.members.contains($0.id) }) { continue }
                let union = chain.dropFirst().reduce(chain[0].frame) { $0.union($1.frame) }
                let r = toScreen(union)
                // Шкала стоит над клипом, а если клип в группе — над заголовком группы.
                let topY = chain.map { clip -> CGFloat in
                    if let g = groupOf(clip.id), let h = groupHeaderRect(g) { return h.minY }
                    return toScreen(clip.frame).minY
                }.min() ?? r.minY
                specs.append(Spec(
                    ruler: CGRect(x: r.minX, y: topY - rulerGap - rulerHeight, width: r.width, height: rulerHeight),
                    originX: r.minX, duration: chain.reduce(0) { $0 + $1.duration }, k: 1))
            }
        }

        let base = CGMutablePath(), seconds = CGMutablePath(), frames = CGMutablePath()
        let labelSteps: [Double] = [1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 1800, 3600]

        for spec in specs {
            let ruler = spec.ruler, duration = spec.duration, k = spec.k
            guard ruler.intersects(dirtyRect), ruler.intersects(bounds) else { continue }

            // Тёмная плашка под шкалой.
            ctx.setFillColor(NSColor(white: 0.06, alpha: 0.96).cgColor)
            ctx.setStrokeColor(NSColor(white: 1, alpha: 0.12).cgColor)
            ctx.setLineWidth(1)
            let cr = min(objectCornerRadius, ruler.height / 2)
            ctx.addPath(CGPath(roundedRect: ruler.insetBy(dx: 0.5, dy: 0.5), cornerWidth: cr, cornerHeight: cr, transform: nil))
            ctx.drawPath(using: .fillStroke)

            // Подписи и деления растут вместе с высотой шкалы.
            let font = NSFont.monospacedDigitSystemFont(ofSize: 9 * k, weight: .regular)
            let majorAttrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor(white: 1, alpha: 0.55)]
            let frameAttrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor(white: 1, alpha: 0.3)]
            // Шаг подписей секунд: первый, при котором подписи не налезают друг на друга.
            let labelStep = labelSteps.first { CGFloat($0) * secondPx >= 46 * k } ?? 3600
            let labelY = ruler.minY + 3 * k

            let visMinX = max(ruler.minX, dirtyRect.minX - 40)
            let visMaxX = min(ruler.maxX, dirtyRect.maxX + 40)
            guard visMaxX > visMinX else { continue }
            let t0 = max(0, Double((visMinX - spec.originX) / secondPx))
            let t1 = min(duration, Double((visMaxX - spec.originX) / secondPx))
            let x = { (t: Double) -> CGFloat in (spec.originX + CGFloat(t) * secondPx).rounded() + 0.5 }

            // Линия прилегает к клипу снизу, деления растут вверх.
            base.move(to: CGPoint(x: visMinX, y: ruler.maxY - 0.5))
            base.addLine(to: CGPoint(x: visMaxX, y: ruler.maxY - 0.5))

            // Кадры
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

            // Секунды: при сильном отдалении — только подписанные, с шагом подписей.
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

    private func applyCamera() {
        noAnimation {
            var t = CATransform3DMakeTranslation(offset.x, offset.y, 0)
            t = CATransform3DScale(t, scale, scale, 1)
            worldLayer.sublayerTransform = t
            updateOverlay()
        }
        needsDisplay = true
        updateFilmstrips()
        updateHover()
    }

    /// Подгрузить кадры ленты для клипов на экране (с запасом по краям).
    private func updateFilmstrips() {
        let margin = bounds.width * 0.25
        let a = toWorld(CGPoint(x: bounds.minX - margin, y: bounds.minY - margin))
        let b = toWorld(CGPoint(x: bounds.maxX + margin, y: bounds.maxY + margin))
        let visible = CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y)
        for item in items { item.requestFilmstrip(visible: visible) }
    }

    private func toScreen(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX * scale + offset.x, y: r.minY * scale + offset.y,
               width: r.width * scale, height: r.height * scale)
    }

    private func toWorld(_ p: CGPoint) -> CGPoint {
        CGPoint(x: (p.x - offset.x) / scale, y: (p.y - offset.y) / scale)
    }

    private var viewCenter: CGPoint { CGPoint(x: bounds.midX, y: bounds.midY) }

    /// Зум с сохранением мировой точки под `anchor` (курсор или центр экрана).
    private func zoom(to newScale: CGFloat, around anchor: CGPoint) {
        stopCameraAnimation()
        let clamped = min(max(newScale, minScale), maxScale)
        let w = toWorld(anchor)
        scale = clamped
        offset = CGPoint(x: anchor.x - w.x * scale, y: anchor.y - w.y * scale)
        applyCamera()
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

    private func updateOverlay() {
        syncTimelineBlocks()
        needsDisplay = true // шкалы под клипами рисуются вместе с сеткой
        let s = window?.backingScaleFactor ?? 2
        for item in items {
            let label = labels[item.id] ?? makeLabel(for: item, scale: s)
            let r = toScreen(item.frame)
            // Слой клипа лежит в мире и масштабируется зумом — радиус делим на масштаб,
            // чтобы на экране он всегда был одинаковым.
            item.layer.cornerRadius = min(objectCornerRadius, r.width / 2, r.height / 2) / scale
            item.setAudioGap(2 / scale) // щель между видео и звуком — 2 точки на экране
            item.setScreenScale(scale)  // разделители кадров — постоянной толщины
            if item.isTimeline {
                // Блок Timeline: подпись по центру чёрного прямоугольника (не скрывается настройкой).
                label.string = item.name
                label.fontSize = 13
                label.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
                label.foregroundColor = NSColor.white.cgColor
                label.backgroundColor = nil
                label.alignmentMode = .center
                label.isHidden = r.width < 48 || item === renamingBlock
                label.frame = CGRect(x: r.minX, y: r.midY - 9, width: r.width, height: 18)
                continue
            }
            let suffix = item.state == .failed ? " · не удалось открыть"
                : item.duration > 0 ? " · \(formatTime(item.duration))" : ""
            let text = item.name + suffix
            label.string = text
            label.foregroundColor = (selection.contains(item.id) ? accent : NSColor(white: 0.62, alpha: 1)).cgColor
            label.isHidden = r.width < 48 || ProjectSettings.shared.hideClipNames
            if hasClipBelow(item) {
                // Снизу вплотную другой клип (слои) — имя кладём на клип, на тёмную плашку.
                let w = (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11, weight: .medium)]).width + 12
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

        let pct = "\(Int((scale * 100).rounded()))%"
        zoomBadge.string = pct
        let bw = CGFloat(pct.count) * 7 + 16
        zoomBadge.frame = CGRect(x: bounds.width - bw - 12, y: bounds.height - 22 - 12, width: bw, height: 22)

        updateGroupHeaders(scale: s)

        hintLayer.isHidden = items.contains { !$0.isTimeline }
        hintLayer.frame = CGRect(x: 0, y: bounds.midY + 90, width: bounds.width, height: 22) // ниже блока Timeline
        positionRenameField()

        updateOutlines()
    }

    private func makeLabel(for item: CanvasItem, scale s: CGFloat) -> CATextLayer {
        let label = CATextLayer()
        label.fontSize = 11
        label.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        label.truncationMode = .end
        label.contentsScale = s
        label.actions = ["position": NSNull(), "bounds": NSNull(), "contents": NSNull(),
                         "hidden": NSNull(), "foregroundColor": NSNull()]
        overlayLayer.insertSublayer(label, below: hoverOutline)
        labels[item.id] = label
        return label
    }

    private func updateOutlines() {
        needsDisplay = true // шкала под клипом зависит от того, на какой клип навели
        noAnimation {
            let sel = CGMutablePath()
            let inSelectedGroups = groups.filter { $0.id != editingGroupID && $0.members.isSubset(of: selection) }
                .reduce(into: Set<UUID>()) { $0.formUnion($1.members) }
            for item in items where selection.contains(item.id) && !inSelectedGroups.contains(item.id) {
                let r = toScreen(item.visualFrame).insetBy(dx: -0.75, dy: -0.75)
                let cr = min(objectCornerRadius + 0.75, r.width / 2, r.height / 2)
                sel.addRoundedRect(in: r, cornerWidth: cr, cornerHeight: cr)
            }
            selectionOutline.path = sel

            if let id = hoveredID, !selection.contains(id), let item = item(with: id) {
                let r = toScreen(item.visualFrame).insetBy(dx: -0.75, dy: -0.75)
                let cr = min(objectCornerRadius + 0.75, r.width / 2, r.height / 2)
                hoverOutline.path = CGPath(roundedRect: r, cornerWidth: cr, cornerHeight: cr, transform: nil)
                hoverOutline.isHidden = false
            } else {
                hoverOutline.isHidden = true
            }
        }
        updatePlayheadLines()
    }

    // MARK: - Chains (clips back to back)

    /// Цепочки клипов, стоящих встык на одной дорожке (конец одного = начало другого,
    /// одинаковый верх). Одиночный клип — цепочка из одного.
    private func clipChains() -> [[CanvasItem]] {
        let ready = items.filter { $0.state == .ready && $0.duration > 0 }
        func next(_ a: CanvasItem) -> CanvasItem? {
            ready.first { $0 !== a && abs($0.frame.minX - a.frame.maxX) < 0.01 && abs($0.frame.minY - a.frame.minY) < 0.5 }
        }
        var hasPrev = Set<UUID>()
        for a in ready { if let b = next(a) { hasPrev.insert(b.id) } }
        var chains: [[CanvasItem]] = []
        for start in ready where !hasPrev.contains(start.id) {
            var chain = [start], seen: Set<UUID> = [start.id]
            while let n = next(chain.last!), !seen.contains(n.id) { chain.append(n); seen.insert(n.id) }
            chains.append(chain)
        }
        return chains
    }

    /// Клипы, связанные с `item`: цепочка встык на одной дорожке и клипы,
    /// вплотную друг над другом (слои). Это то, что играет вместе.
    private func component(of item: CanvasItem) -> [CanvasItem] {
        let ready = items.filter { $0.state == .ready && $0.duration > 0 }
        guard ready.contains(where: { $0 === item }) else { return [item] }
        func linked(_ a: CanvasItem, _ b: CanvasItem) -> Bool {
            let f = a.frame, g = b.frame
            let sameRow = abs(f.minY - g.minY) < 0.5 && (abs(f.maxX - g.minX) < 0.01 || abs(g.maxX - f.minX) < 0.01)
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

    /// Клип, видео которого видно в превью на мировой координате x: из клипов, стоящих
    /// друг над другом, побеждает верхний (как верхняя дорожка в монтажке).
    private func visibleClip(for item: CanvasItem, atWorldX x: CGFloat) -> CanvasItem {
        component(of: item)
            .filter { $0.kind == .video && $0.frame.minX <= x && x <= $0.frame.maxX }
            .min { ($0.frame.minY, -$0.frame.minX) < ($1.frame.minY, -$1.frame.minX) } ?? item
    }

    /// Вплотную под клипом стоит другой клип (стопка слоёв).
    private func hasClipBelow(_ item: CanvasItem) -> Bool {
        let f = item.frame
        return items.contains {
            $0 !== item && abs($0.frame.minY - f.maxY) < 0.5
                && f.minX < $0.frame.maxX - 0.01 && $0.frame.minX < f.maxX - 0.01
        }
    }

    /// Где клип начинается в своей цепочке и сколько длится вся цепочка.
    private func chainContext(_ item: CanvasItem) -> (offset: Double, total: Double) {
        for chain in clipChains() where chain.contains(where: { $0 === item }) {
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

    /// Двойной клик: разрезать клип по кадру под курсором на два куска.
    private func razor(_ item: CanvasItem, atWorldX x: CGFloat) {
        let t = clipTime(item, worldX: x)
        let oneFrame = 1 / ProjectSettings.shared.frameRate.fps
        guard t >= oneFrame - 1e-6, item.duration - t >= oneFrame - 1e-6 else { NSSound.beep(); return }
        stopPlayback()
        miniPlayer.detach(itemID: item.id) // у левого куска изменилась длина — переподключим
        let undoState = snapshot()
        guard let right = item.split(at: t),
              let index = items.firstIndex(where: { $0 === item }) else { return }
        items.insert(right, at: index + 1)
        registry[right.id] = right
        recordUndo(undoState, name: "Разрез")
        for i in groups.indices where groups[i].members.contains(item.id) { groups[i].members.insert(right.id) }
        noAnimation { worldLayer.insertSublayer(right.layer, above: item.layer) }
        selection = [right.id]
        playhead = (right.id, 0)
        noAnimation { updateOverlay() }
        updateFilmstrips()
        updateHover()
    }

    // MARK: - Playhead (yellow line)

    /// Время в клипе под мировой точкой x, по кадрам проекта.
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
            // Клип в группе: линия идёт по всей высоте группы — от шкалы (когда она видна)
            // через заголовок до самого нижнего клипа.
            let frames = items.filter { g.members.contains($0.id) }.map(\.frame)
            if let first = frames.first { bottom = toScreen(frames.dropFirst().reduce(first) { $0.union($1) }).maxY }
            let rulerShown = g.id == editingGroupID || !rulerActiveIDs().isDisjoint(with: g.members)
            top = header.minY - (rulerShown ? rulerGap + rulerHeight : 0)
        }
        // Клип в дорожке timeline: линия заходит и в её постоянную шкалу.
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

    /// Пробел или кнопка Play: играть в превью с жёлтой линии / остановить.
    private func togglePlayback() {
        if miniPlayer.isPlaying || playbackTask != nil {
            stopPlayback()
            updatePlayheadLines()
            return
        }
        // Если стоит жёлтая линия плейхеда — всегда играем с неё.
        if let ph = playhead, let item = item(with: ph.itemID),
           item.state == .ready, item.duration > 0 {
            startPlayback(item: item, at: ph.time)
            return
        }
        // Иначе, если выбран блок Timeline — играем его дорожку с начала.
        if let block = items.first(where: { $0.isTimeline && selection.contains($0.id) }) {
            startTimelinePlayback(block)
            return
        }
        NSSound.beep()
    }

    private func startPlayback(item: CanvasItem, at time: Double) {
        // Играет всё, что связано с клипом: цепочка встык и клипы, стоящие друг над другом.
        let clips = component(of: item)
        let x0 = clips.map { $0.frame.minX }.min() ?? item.frame.minX
        let total = Double(((clips.map { $0.frame.maxX }.max() ?? item.frame.maxX) - x0) / Timeline.secondWidth)
        let at = Double((item.frame.minX - x0) / Timeline.secondWidth) + time
        // Линия в самом конце — играем с начала.
        let start = at >= total - 1 / ProjectSettings.shared.frameRate.fps ? 0 : at
        let first = clips.min { $0.frame.minX < $1.frame.minX } ?? item
        let name = clips.count == 1 ? first.name : "\(first.name) + ещё \(clips.count - 1)"
        play(clips, originX: x0, from: start, name: name)
    }

    /// Клик по блоку Timeline: жёлтая линия встаёт в начало его дорожки — на клип,
    /// который виден в первый момент (из слоёв — верхнее видео, иначе аудио).
    private func movePlayheadToTimelineStart(_ block: CanvasItem) {
        let x0 = block.frame.maxX
        let covering = attachedClips(to: block).filter { $0.frame.minX <= x0 + 0.01 && x0 < $0.frame.maxX - 0.01 }
        let pool = covering.contains { $0.kind == .video } ? covering.filter { $0.kind == .video } : covering
        guard let clip = pool.min(by: { $0.frame.minY < $1.frame.minY }) else { return }
        let local = max(0, Double((x0 - clip.frame.minX) / Timeline.secondWidth))
        playhead = (clip.id, local)
        updatePlayheadLines()

        // Превью сразу показывает первый кадр таймлайна (время подписано от начала таймлайна).
        // Только если превью уже открыто — само оно не открывается.
        guard clip.kind == .video, isPreviewVisible, !miniPlayer.isPlaying, playbackTask == nil else { return }
        let end = attachedClips(to: block).map(\.frame.maxX).max() ?? x0
        miniPlayer.showFrame(item: clip, sourceTime: clip.sourceStart + local, cursor: viewCenter, bounds: bounds,
                             displayOffset: -local, displayTotal: Double((end - x0) / Timeline.secondWidth))
    }

    /// Дорожка блока Timeline с самого начала: время 0 — правый край блока (как в экспорте).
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
                fps: fps
            )
        }
    }

    /// Показать кадр клипа через кэшированную упакованную композицию (и заранее прогреть её,
    /// если ещё не собрана — тогда первый же Space стартанёт мгновенно).
    private func scrubOrWarmSequence(clip: CanvasItem, at localTime: Double) {
        let clips = component(of: clip)
        let x0 = clips.map { $0.frame.minX }.min() ?? clip.frame.minX
        let rate = ProjectSettings.shared.frameRate
        let layers = clips.map {
            SequenceBuilder.Layer(item: $0, start: Double(($0.frame.minX - x0) / Timeline.secondWidth), order: $0.frame.minY)
        }
        let key = sequenceKey(layers: layers, fps: rate.fps)
        let compTime = Double((clip.frame.minX - x0) / Timeline.secondWidth) + localTime

        if let cached = cachedSequence, cached.key == key {
            warmSequenceTask?.cancel()
            warmSequenceTask = nil
            miniPlayer.scrubSequence(cached.result.playerItem, to: compTime,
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
            let target = Double((phClip.frame.minX - x0) / Timeline.secondWidth) + ph.time
            self.miniPlayer.scrubSequence(built.playerItem, to: target,
                                          total: built.total, aspect: built.aspect, bounds: self.bounds)
        }
    }

    /// Собрать клипы в композицию (время 0 — мировая x `originX`) и играть в превью с момента `start`.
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
        needsDisplay = true // шкала играющих клипов появляется
        previewPanel?.setAspect(built.aspect)
        miniPlayer.playSequence(built.playerItem, name: name, total: built.total,
                                aspect: built.aspect, hasVideo: built.videoComposition != nil, from: start)
        updatePlayheadLines()
    }

    private func stopPlayback() {
        needsDisplay = true // шкала играющей цепочки скрывается
        playbackTask?.cancel()
        playbackTask = nil
        miniPlayer.stop()
        playingChain = []
    }

    /// Какой клип показан в момент `t` композиции (из перекрывающихся — верхний)
    /// и какое место в нём. Пока ни один клип не покрывает момент — nil.
    private func locate(compositionTime t: Double) -> (CanvasItem, Double)? {
        let x = playingOriginX + CGFloat(t) * Timeline.secondWidth
        let covering = playingChain.filter { c in
            items.contains { $0 === c } && c.frame.minX <= x + 0.001 && x < c.frame.maxX + 0.001
        }
        // Линия идёт по видео, которое сейчас в кадре; где видео нет — по аудиоклипу.
        let pool = covering.contains { $0.kind == .video } ? covering.filter { $0.kind == .video } : covering
        guard let top = pool.min(by: { ($0.frame.minY, -$0.frame.minX) < ($1.frame.minY, -$1.frame.minX) }) else { return nil }
        return (top, min(max(Double((x - top.frame.minX) / Timeline.secondWidth), 0), top.duration))
    }

    private func clearPlayhead() {
        stopPlayback()
        playhead = nil
        refreshActiveSubtitle(item: nil, localTime: 0)
        updatePlayheadLines()
    }

    /// Обновить текст субтитра на видеовьюпорте и плавающем превью.
    private func refreshActiveSubtitle(item explicitItem: CanvasItem? = nil, localTime explicitLocal: Double? = nil) {
        guard ProjectSettings.shared.showSubtitles else {
            miniPlayer.setSubtitle(nil)
            previewPanel?.setSubtitle(nil)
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
            text = clip.subtitleText(atClipTime: local)
            // Если у верхнего клипа (например, B-roll) нет субтитров — ищем субтитры у клипов на том же времени X.
            if text == nil {
                let worldX = clip.frame.minX + Timeline.width(forSeconds: local)
                for other in items where other !== clip && other.state == .ready && !other.subtitles.isEmpty
                    && other.frame.minX <= worldX + 0.01 && worldX <= other.frame.maxX + 0.01 {
                    let otherLocal = Double((worldX - other.frame.minX) / Timeline.secondWidth)
                    if let found = other.subtitleText(atClipTime: otherLocal) {
                        text = found
                        break
                    }
                }
            }
        }
        miniPlayer.setSubtitle(text)
        previewPanel?.setSubtitle(text)
    }

    // MARK: - Hover & mini player

    private func timelineRulerHit(screen p: CGPoint) -> TimelineRuler? {
        timelineRulers().first { $0.rect.contains(p) }
    }

    private func clipOnRuler(_ ruler: TimelineRuler, atWorldX x: CGFloat) -> CanvasItem? {
        let covering = ruler.clips.filter { $0.state == .ready && $0.duration > 0 && x >= $0.frame.minX && x <= $0.frame.maxX }
        if let top = covering.min(by: { $0.frame.minY < $1.frame.minY }) {
            return top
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
        } else if !miniPlayer.isPlaying, clip.kind == .video {
            scrubOrWarmSequence(clip: clip, at: t)
        }
        updatePlayheadLines()
    }

    private func updateHover() {
        guard case .none = drag, let p = lastMouse, !spaceHeld,
              window?.isKeyWindow == true, bounds.contains(p) else {
            if hoveredID != nil { hoveredID = nil; updateOutlines() }
            hoveredEdge = nil
            miniPlayer.setHovered(false)
            miniPlayer.hide()
            updatePlayheadLines()
            return
        }

        // Наведение на сам вьюпорт: показываем кнопку Play/Pause и не трогаем клипы под ним.
        if miniPlayer.hitTest(screen: p) {
            miniPlayer.setHovered(true)
            if hoveredID != nil { hoveredID = nil; updateOutlines() }
            if hoveredEdge != nil { hoveredEdge = nil; updateCursor() }
            updatePlayheadLines()
            return
        }
        miniPlayer.setHovered(false)

        // Наведение на чёрную шкалу timeline — показываем тонкую жёлтую линию предпросмотра плейхеда.
        if let ruler = timelineRulerHit(screen: p) {
            if hoveredID != nil { hoveredID = nil; updateOutlines() }
            if hoveredEdge != nil { hoveredEdge = nil; updateCursor() }
            let w = toWorld(p)
            if let clip = clipOnRuler(ruler, atWorldX: w.x) {
                let t = clipTime(clip, worldX: min(max(w.x, clip.frame.minX), clip.frame.maxX))
                noAnimation {
                    hoverLine.frame = lineRect(clip, time: t, width: 1)
                    hoverLine.isHidden = false
                }
                if !miniPlayer.isPlaying, playhead == nil, clip.kind == .video {
                    let fraction = clip.duration > 0 ? min(max(t / clip.duration, 0), 1) : 0
                    prepareDisplay(for: clip)
                    miniPlayer.show(item: clip, fraction: fraction, cursor: p, bounds: bounds)
                }
            }
            if let ph = playhead, let item = item(with: ph.itemID) {
                noAnimation {
                    playheadLine.frame = lineRect(item, time: ph.time, width: 2)
                    playheadLine.isHidden = false
                }
            }
            return
        }

        if let hit = edgeHit(screen: p) {
            hoveredEdge = (hit.item.id, hit.edge)
            if hoveredID != hit.item.id { hoveredID = hit.item.id; updateOutlines() }
            miniPlayer.hide()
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
        }
        updatePlayheadLines()
        if miniPlayer.isPlaying || playhead != nil { return } // пока играет или стоит плейхед — наведение не сбрасывает композицию в AVPlayer
        if let item = hit, item.state == .ready, item.duration > 0, item.kind == .video {
            // Где клипы стоят друг над другом — в превью верхнее видео.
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
        else if let e = hoveredEdge?.edge { (e.isTrim ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).set() }
        else { NSCursor.arrow.set() }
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

        // Клик по зафиксированному вьюпорту: по кнопке — Play/Pause, иначе — перетаскивание.
        if miniPlayer.hitTest(screen: p) {
            if miniPlayer.playPauseHitTest(screen: p) {
                togglePlayback()
            } else {
                drag = .miniPlayer(offset: CGSize(
                    width: p.x - miniPlayer.layer.frame.minX,
                    height: p.y - miniPlayer.layer.frame.minY
                ))
            }
            return
        }

        // Клик по чёрной шкале timeline — ставим жёлтую линию плейхеда (и поддерживаем скраббинг).
        if let ruler = timelineRulerHit(screen: p) {
            let w = toWorld(p)
            scrubPlayhead(on: ruler, atWorldX: w.x, restartIfPlaying: true)
            drag = .scrubRuler(ruler)
            noAnimation { updateOverlay() }
            return
        }

        if let hit = edgeHit(screen: p) {
            if !selection.contains(hit.item.id) { selection = [hit.item.id] }
            if hit.edge.isTrim {
                beginUndoableDrag("Подрезка")
                drag = .trim(beginTrim(hit.item, edge: hit.edge))
            } else {
                beginUndoableDrag("Высота клипа")
                drag = .resize(itemID: hit.item.id, edge: hit.edge)
            }
            miniPlayer.hide()
            if hit.edge.isTrim { showTrimFrame(hit.item, edge: hit.edge, cursor: p) } // кадр на краю сразу
            noAnimation { updateOverlay() }
            return
        }

        let w = toWorld(p)
        if let group = groupHeaderHit(screen: p) {
            // Заголовок группы: клик выделяет и тащит группу, двойной клик открывает её.
            clearPlayhead()
            if event.clickCount == 2 {
                enterGroup(group, selecting: nil)
            } else {
                exitGroupEditing()
                if event.modifierFlags.contains(.shift) { selection.formUnion(group.members) } else { selection = group.members }
                let origins = moveOrigins()
                beginUndoableDrag("Перемещение")
                drag = .move(startWorld: w, origins: origins)
            }
        } else if let item = hitTest(world: w) {
            if event.clickCount == 2 {
                if item.isTimeline { beginRename(item); return }
                // Двойной клик по закрытой группе — открыть её; иначе — razor cut.
                if let g = groupOf(item.id), g.id != editingGroupID {
                    enterGroup(g, selecting: item)
                } else {
                    razor(item, atWorldX: w.x)
                }
                return
            }
            // Клик по клипу вне открытой группы закрывает её.
            if let e = editingGroupID, groupOf(item.id)?.id != e { exitGroupEditing() }
            if item.state == .ready, item.duration > 0 {
                let t = clipTime(item, worldX: w.x)
                playhead = (item.id, t)
                if miniPlayer.isPlaying || playbackTask != nil { // играет — продолжаем отсюда
                    startPlayback(item: item, at: t)
                } else if item.kind == .video {
                    scrubOrWarmSequence(clip: item, at: t)
                }
                updatePlayheadLines()
            } else if item.isTimeline {
                movePlayheadToTimelineStart(item)
            }
            // Клип закрытой группы выделяет всю группу; в открытой — только себя.
            let unit = selectionUnit(for: item)
            if event.modifierFlags.contains(.shift) {
                if unit.isSubset(of: selection) { selection.subtract(unit) } else { selection.formUnion(unit) }
            } else if !selection.contains(item.id) {
                selection = unit
            }
            if selection.contains(item.id) {
                let origins = moveOrigins()
                beginUndoableDrag("Перемещение")
                drag = .move(startWorld: w, origins: origins)
            }
        } else if let group = editingAreaHit(screen: p) {
            // Пустое место внутри открытой группы — рамка выделения по её клипам.
            clearPlayhead()
            let base = event.modifierFlags.contains(.shift) ? selection : []
            selection = base
            drag = .marquee(start: p, base: base, limit: group.members)
        } else {
            clearPlayhead() // клик по пустому канвасу убирает жёлтую линию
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
            applyCamera()
        case .move(let start, let origins):
            miniPlayer.hide()
            let w = toWorld(p)
            let free = event.modifierFlags.contains(.command) // ⌘ — без привязок
            let delta = snappedMoveDelta(raw: CGSize(width: w.x - start.x, height: w.y - start.y),
                                         origins: origins, free: free)
            for item in items {
                if let o = origins[item.id] {
                    item.frame.origin = CGPoint(x: o.x + delta.width, y: o.y + delta.height)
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
                break // подрезка идёт через .trim
            }
            item.frame = f
            noAnimation { updateOverlay() }
        case .trim(let st):
            guard let item = item(with: st.itemID) else { break }
            updateTrim(item, st, toWorldX: toWorld(p).x)
            showTrimFrame(item, edge: st.edge, cursor: p)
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
        if case .trim(let st) = drag {
            miniPlayer.labelOverride = nil
            miniPlayer.detach(itemID: st.itemID) // наведение подключит клип с новыми границами
        }
        drag = .none
        if let pending = dragSnapshot {
            dragSnapshot = nil
            if pending.snapshot != snapshot() { recordUndo(pending.snapshot, name: pending.name) }
        }
        noAnimation { snapGuide.isHidden = true; marqueeLayer.isHidden = true }
        updateFilmstrips()
        lastMouse = location(event)
        updateCursor()
        updateHover()
    }

    // Средняя кнопка мыши — пан.
    override func otherMouseDown(with event: NSEvent) {
        stopCameraAnimation()
        drag = .pan(last: location(event))
        updateCursor()
        miniPlayer.hide()
    }

    override func otherMouseDragged(with event: NSEvent) { mouseDragged(with: event) }
    override func otherMouseUp(with event: NSEvent) { mouseUp(with: event) }

    /// Трекпад: два пальца — пан. ⌘/Ctrl + скролл (или колесо мыши) — зум к курсору.
    override func scrollWheel(with event: NSEvent) {
        stopCameraAnimation()
        let p = location(event)
        lastMouse = p
        let precise = event.hasPreciseScrollingDeltas
        if event.modifierFlags.contains(.command) || event.modifierFlags.contains(.control) {
            let dy = precise ? event.scrollingDeltaY : event.scrollingDeltaY * 8
            zoom(to: scale * exp(dy * 0.01), around: p)
        } else {
            let k: CGFloat = precise ? 1 : 10
            offset.x += event.scrollingDeltaX * k
            offset.y += event.scrollingDeltaY * k
            applyCamera()
        }
    }

    /// Пинч на трекпаде.
    override func magnify(with event: NSEvent) {
        let p = location(event)
        lastMouse = p
        zoom(to: scale * (1 + event.magnification), around: p)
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
        case 24, 69: // = и + на цифровой клавиатуре
            zoomIn(nil)
        case 27, 78: // - и - на цифровой клавиатуре
            zoomOut(nil)
        case 29 where flags.contains(.shift): // Shift+0
            zoomToActualSize(nil)
        case 18 where flags.contains(.shift): // Shift+1
            zoomToFit(nil)
        case 51, 117: // backspace, forward delete
            delete(nil)
        case 17 where !flags.contains(.shift): // T — к блоку Timeline (по кругу, если их несколько)
            jumpToNextTimeline()
        case 35 where flags.intersection([.shift, .control, .option]).isEmpty: // P — плавающее превью
            if !event.isARepeat { togglePreview(nil) }
        case 53: // esc: выйти из группы (она останется выделенной) или снять выделение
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

    /// Клип, к которому относится команда: из контекстного меню или единственный выделенный.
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
        pb.writeObjects(urls as [NSURL]) // это файлы — их можно вставить и в Finder
    }

    /// Вставка: сразу после клипа (контекстное меню или один выделенный клип),
    /// в точку правого клика по пустому месту или в центр экрана.
    @objc func paste(_ sender: Any?) {
        let urls = videoURLs(from: NSPasteboard.general)
        guard !urls.isEmpty else { NSSound.beep(); return }
        if let item = targetItem(sender) {
            addVideos(urls, at: CGPoint(x: item.frame.maxX, y: item.frame.midY), after: item)
        } else if let p = ((sender as? NSMenuItem)?.representedObject as? NSValue)?.pointValue {
            addVideos(urls, at: p)
        } else {
            addVideos(urls, at: toWorld(viewCenter))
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
        NotificationCenter.default.addObserver(
            self, selector: #selector(previewWillClose),
            name: NSWindow.willCloseNotification, object: panel)
        previewPanel = panel
        return panel
    }

    @objc private func previewWillClose(_ note: Notification) {
        miniPlayer.showsOverlay = true
        if miniPlayer.isPlaying {
            updatePlayheadLines()
        } else {
            updateHover()
        }
    }

    // MARK: - Timeline block & export

    /// Клипы, прикреплённые к правой стороне блока (их начало на правом краю блока),
    /// вместе со всем, что с ними связано: цепочка встык и слои.
    private func attachedClips(to block: CanvasItem) -> [CanvasItem] {
        let f = block.frame
        let seeds = items.filter {
            $0.state == .ready && abs($0.frame.minX - f.maxX) < 0.5
                && $0.frame.minY < f.maxY && $0.frame.maxY > f.minY
        }
        var result: [CanvasItem] = []
        for seed in seeds {
            for c in component(of: seed) where !result.contains(where: { $0 === c }) { result.append(c) }
        }
        return result
    }

    /// Что едет при перетаскивании: выделенное, а у блока Timeline — ещё и прикреплённая дорожка.
    private func moveOrigins() -> [UUID: CGPoint] {
        var ids = selection
        for item in items where item.isTimeline && selection.contains(item.id) {
            ids.formUnion(attachedClips(to: item).map(\.id))
        }
        return Dictionary(uniqueKeysWithValues: items.filter { ids.contains($0.id) }.map { ($0.id, $0.frame.origin) })
    }

    private func targetBlock(_ sender: Any?) -> CanvasItem? {
        if let item = (sender as? NSMenuItem)?.representedObject as? CanvasItem, item.isTimeline { return item }
        if let sel = items.first(where: { $0.isTimeline && selection.contains($0.id) }) { return sel }
        let blocks = items.filter(\.isTimeline)
        return blocks.count == 1 ? blocks[0] : nil
    }

    @objc func addTimeline(_ sender: Any?) {
        let p = ((sender as? NSMenuItem)?.representedObject as? NSValue)?.pointValue ?? toWorld(viewCenter)
        let size = CanvasItem.timelineSize
        recordUndo(snapshot(), name: "Добавление timeline")
        let block = CanvasItem(timelineAt: Timeline.snap(CGPoint(x: p.x - size.width / 2, y: p.y - size.height / 2)))
        registry[block.id] = block
        items.append(block)
        noAnimation { worldLayer.addSublayer(block.layer) }
        selection = [block.id]
        noAnimation { updateOverlay() }
    }

    /// Экспорт прикреплённой к блоку дорожки: время 0 — правый край блока.
    @objc func exportTimeline(_ sender: Any?) {
        guard let window, let block = targetBlock(sender) else { NSSound.beep(); return }
        let x0 = block.frame.maxX
        let sw = Timeline.secondWidth
        let clips = attachedClips(to: block).filter { $0.frame.maxX > x0 + 0.01 }
        guard !clips.isEmpty else {
            TimelineExporter.fail("К блоку Timeline не прикреплено видео. Придвиньте клип к его правой стороне.", in: window)
            return
        }
        stopPlayback()
        let layers = clips.map {
            SequenceBuilder.Layer(item: $0, start: Double(($0.frame.minX - x0) / sw), order: $0.frame.minY)
        }
        TimelineExporter.run(layers: layers, fps: ProjectSettings.shared.frameRate.fps, name: block.name, in: window)
    }

    // MARK: - Default block, rename, jump

    /// На пустом канвасе сразу стоит один блок Timeline: его правый край — в начале координат,
    /// так что видео, брошенное в центр, удобно прикрепить справа.
    private func addDefaultTimeline() {
        let size = CanvasItem.timelineSize
        let block = CanvasItem(timelineAt: CGPoint(x: -size.width, y: -size.height / 2))
        registry[block.id] = block
        items.append(block)
        noAnimation { worldLayer.addSublayer(block.layer) }
    }

    private var renameField: NSTextField?
    private var renamingBlock: CanvasItem?

    @objc func renameTimeline(_ sender: Any?) {
        guard let block = targetBlock(sender) else { NSSound.beep(); return }
        beginRename(block)
    }

    /// Поле ввода прямо на месте надписи блока. Enter или клик мимо — сохранить, Esc — отменить.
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
        field.layer?.zPosition = 100 // поверх слоёв канваса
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

    private func endRename(commit: Bool) {
        guard let field = renameField, let block = renamingBlock else { return }
        renameField = nil
        renamingBlock = nil
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        field.removeFromSuperview()
        if commit, !text.isEmpty, text != block.name {
            recordUndo(snapshot(), name: "Переименование timeline")
            block.title = text
        }
        window?.makeFirstResponder(self)
        noAnimation { updateOverlay() }
    }

    /// Последний блок, к которому прыгали по T, — следующий нажатие берёт по порядку создания.
    private var lastJumpBlockID: UUID?

    /// T: показать блок Timeline вместе с его дорожкой. Блоков несколько — по кругу.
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
        // Вписать блок с дорожкой, но не ближе 100%.
        let s = min(max(min(avail.width / union.width, avail.height / union.height), minScale), 1)
        animateCamera(toScale: s, center: CGPoint(x: union.midX, y: union.midY))
    }

    private var cameraAnimation: Timer?

    private func stopCameraAnimation() {
        cameraAnimation?.invalidate()
        cameraAnimation = nil
    }

    /// Плавный перелёт камеры: масштаб меняется в логарифме, центр — по прямой в мире.
    private func animateCamera(toScale s1: CGFloat, center c1: CGPoint, duration: Double = 0.4) {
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
                self.applyCamera()
            }
        }
    }

    // MARK: - Audio: detach / merge

    /// Отделить звук видео в отдельный аудиоклип прямо под видео (вплотную — он остаётся
    /// в той же стопке и звучит при воспроизведении и экспорте).
    @objc func detachAudio(_ sender: Any?) {
        guard let video = targetItem(sender), video.kind == .video,
              let link = video.audio, let range = video.audibleRange else { NSSound.beep(); return }
        recordUndo(snapshot(), name: "Отделение аудио")
        let length = range.upperBound - range.lowerBound
        // Раскладка не меняется: картинка остаётся на месте, полоса звука становится
        // отдельным клипом там же, где была. Меняются только углы (у каждого свои 4).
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
        noAnimation { worldLayer.insertSublayer(clip.layer, above: video.layer) }
        for i in groups.indices where groups[i].members.contains(video.id) { groups[i].members.insert(clip.id) }
        selection = [clip.id]
        noAnimation { updateOverlay() }
        updateFilmstrips()
    }

    /// Выделены ровно одно видео без звука и один аудиоклип.
    private func mergePair() -> (video: CanvasItem, audio: CanvasItem)? {
        let picked = items.filter { selection.contains($0.id) && $0.state == .ready }
        guard picked.count == 2,
              let video = picked.first(where: { $0.kind == .video }),
              let audio = picked.first(where: { $0.kind == .audio }),
              video.audibleRange == nil else { return nil }
        return (video, audio)
    }

    /// Прикрепить аудиоклип к видео: звук остаётся там же по времени, если перекрывает видео,
    /// иначе ставится с начала видео. Аудиоклип исчезает с канваса — теперь это звук видео.
    @objc func mergeAudio(_ sender: Any?) {
        guard let (video, audio) = mergePair(), let source = audio.audio else { NSSound.beep(); return }
        recordUndo(snapshot(), name: "Объединение видео и аудио")
        let overlaps = audio.frame.maxX > video.frame.minX && audio.frame.minX < video.frame.maxX
        let startInVideo = overlaps ? Double((audio.frame.minX - video.frame.minX) / Timeline.secondWidth) : 0
        video.audio = LinkedAudio(asset: source.asset, url: source.url, zero: audio.sourceStart - startInVideo,
                                  rangeStart: audio.sourceStart, rangeEnd: audio.sourceStart + audio.duration)
        // Полоса звука добавляется под картинкой: клип выше на половину, картинка того же размера.
        video.frame.size.height = (video.frame.height * 1.5).rounded()
        video.relayout()
        miniPlayer.detach(itemID: video.id)
        miniPlayer.detach(itemID: audio.id)
        stopPlayback()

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

    private func snapshot() -> Snapshot {
        Snapshot(items: items.map { ItemState(id: $0.id, frame: $0.frame, sourceStart: $0.sourceStart,
                                              duration: $0.duration, ready: $0.state == .ready,
                                              title: $0.isTimeline ? $0.title : "", audio: $0.audio) },
                 groups: groups, groupCounter: groupCounter)
    }

    /// Запомнить состояние `before` как шаг отмены с названием `name`.
    private func recordUndo(_ before: Snapshot, name: String) {
        guard let um = window?.undoManager else { return }
        um.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated { target.restore(before, name: name) }
        }
        um.setActionName(name)
    }

    private func beginUndoableDrag(_ name: String) {
        dragSnapshot = (snapshot(), name)
    }

    /// Применить снимок. Текущее состояние регистрируется встречным шагом —
    /// так undo становится redo и наоборот.
    private func restore(_ snap: Snapshot, name: String) {
        recordUndo(snapshot(), name: name)
        stopPlayback()
        warmSequenceTask?.cancel()
        warmSequenceTask = nil
        cachedSequence = nil
        miniPlayer.detachAll()

        let keep = Set(snap.items.map(\.id))
        for item in items where !keep.contains(item.id) {
            item.layer.removeFromSuperlayer()
            labels.removeValue(forKey: item.id)?.removeFromSuperlayer()
        }
        items = snap.items.compactMap { st in
            guard let item = registry[st.id] else { return nil }
            if st.ready, item.state == .ready {
                item.audio = st.audio
                item.restore(sourceStart: st.sourceStart, duration: st.duration, frame: st.frame)
            } else {
                if item.isTimeline { item.frame = st.frame; item.title = st.title } else { item.frame.origin = st.frame.origin }
            }
            return item
        }
        noAnimation {
            for item in items { worldLayer.addSublayer(item.layer) } // порядок слоёв = порядок клипов
        }
        groups = snap.groups
        groupCounter = snap.groupCounter

        selection.formIntersection(keep)
        if let ph = playhead, !keep.contains(ph.itemID) { playhead = nil }
        dropStaleEditing()
        hoveredID = nil
        noAnimation { updateOverlay() }
        updateFilmstrips()
        updateHover()
    }

    @objc func undo(_ sender: Any?) { window?.undoManager?.undo() }
    @objc func redo(_ sender: Any?) { window?.undoManager?.redo() }

    /// Не во время перетаскивания — иначе undo сломает незаконченное действие.
    private var isIdle: Bool { if case .none = drag { return true } else { return false } }

    // MARK: - Groups

    /// Добавить к набору клипов все клипы их групп.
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

    /// Клип в закрытой группе: правится только вместе с группой.
    private func isLocked(_ item: CanvasItem) -> Bool {
        guard let g = groupOf(item.id) else { return false }
        return g.id != editingGroupID
    }

    /// Что выделяет клик по клипу: сам клип или всю его закрытую группу.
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

    /// Открытая группа исчезла (разгруппировали / удалили клипы) — выходим из неё.
    private func dropStaleEditing() {
        if let id = editingGroupID, !groups.contains(where: { $0.id == id }) { editingGroupID = nil }
    }

    @objc func editGroup(_ sender: Any?) {
        guard let item = (sender as? NSMenuItem)?.representedObject as? CanvasItem,
              let g = groupOf(item.id) else { return }
        enterGroup(g, selecting: item)
    }

    @objc func groupSelection(_ sender: Any?) {
        // Блок Timeline в группы не входит.
        let selection = Set(selection.filter { item(with: $0)?.isTimeline == false })
        guard !selection.isEmpty else { NSSound.beep(); return }
        recordUndo(snapshot(), name: "Группировка")
        // Вложенных групп пока нет: клипы уходят из старых групп в новую.
        for i in groups.indices { groups[i].members.subtract(selection) }
        groups.removeAll { $0.members.isEmpty }
        groupCounter += 1
        groups.append(CanvasGroup(name: "Группа \(groupCounter)", members: selection))
        editingGroupID = nil
        noAnimation { updateOverlay() }
    }

    @objc func ungroupSelection(_ sender: Any?) {
        let undoState = snapshot()
        let before = groups.count
        groups.removeAll { !$0.members.isDisjoint(with: selection) }
        if groups.count == before { NSSound.beep() } else { recordUndo(undoState, name: "Разгруппировка") }
        dropStaleEditing()
        noAnimation { updateOverlay() }
    }

    // MARK: Group header (цветной прямоугольник с названием над шкалой)

    private final class GroupHeader {
        let layer = CALayer()
        let text = CATextLayer()
    }

    /// Цвета групп: (название, заливка, цвет текста).
    private static let groupPalette: [(name: String, color: NSColor, text: NSColor)] = [
        ("Серый", NSColor(calibratedWhite: 0.36, alpha: 1), .white),
        ("Красный", NSColor(calibratedRed: 0.80, green: 0.28, blue: 0.27, alpha: 1), .white),
        ("Оранжевый", NSColor(calibratedRed: 0.88, green: 0.52, blue: 0.20, alpha: 1), .white),
        ("Жёлтый", NSColor(calibratedRed: 0.90, green: 0.76, blue: 0.22, alpha: 1), NSColor(calibratedWhite: 0.1, alpha: 1)),
        ("Зелёный", NSColor(calibratedRed: 0.30, green: 0.62, blue: 0.38, alpha: 1), .white),
        ("Бирюзовый", NSColor(calibratedRed: 0.20, green: 0.60, blue: 0.62, alpha: 1), .white),
        ("Синий", NSColor(calibratedRed: 0.25, green: 0.50, blue: 0.85, alpha: 1), .white),
        ("Фиолетовый", NSColor(calibratedRed: 0.55, green: 0.38, blue: 0.80, alpha: 1), .white),
        ("Розовый", NSColor(calibratedRed: 0.80, green: 0.38, blue: 0.60, alpha: 1), .white),
    ]

    private static func swatch(_ color: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
            color.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
    }

    /// Место заголовка: прямо над клипами, на всю ширину группы (от первого клипа до последнего).
    /// Шкала при наведении рисуется ещё выше — над заголовком.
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

    /// Пустое место внутри открытой группы (невидимая область вокруг её клипов) —
    /// отсюда тянется рамка выделения по клипам группы.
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
        var alive = Set<UUID>()
        let editing = CGMutablePath()
        for g in groups {
            guard let r = groupHeaderRect(g) else { continue }
            alive.insert(g.id)
            let isEditing = g.id == editingGroupID
            let isSelected = isEditing || g.members.isSubset(of: selection)
            let header = groupHeaders[g.id] ?? { let h = makeGroupHeader(scale: s); groupHeaders[g.id] = h; return h }()
            let style = Self.groupPalette[min(g.colorIndex, Self.groupPalette.count - 1)]

            header.layer.frame = r
            header.layer.backgroundColor = style.color.cgColor
            header.layer.borderWidth = isSelected ? 1.5 : 0
            header.text.contentsScale = s
            header.text.string = isEditing ? "\(g.name) · редактирование (Esc — выйти)" : g.name
            header.text.foregroundColor = style.text.cgColor
            header.text.frame = CGRect(x: 8, y: (r.height - 14) / 2, width: max(r.width - 16, 0), height: 14)
            header.text.isHidden = r.width < 40
            if isEditing, let box = groupScreenRect(g) { editing.addRoundedRect(in: box, cornerWidth: objectCornerRadius, cornerHeight: objectCornerRadius) }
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
        recordUndo(snapshot(), name: "Цвет группы")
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
            // Правый клик по заголовку группы: выбор цвета и действия с группой.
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
            add("Редактировать группу", #selector(editGroup(_:)), group.members.first.flatMap { item(with: $0) })
            add("Разгруппировать", #selector(ungroupSelection(_:)), nil)
            menu.addItem(.separator())
            add("Удалить группу с клипами", #selector(delete(_:)), nil)
        } else if let item = hitTest(world: w), item.isTimeline {
            if let e = editingGroupID, groupOf(item.id)?.id != e { exitGroupEditing() }
            selection = [item.id]
            noAnimation { updateOverlay() }
            add("Экспортировать…", #selector(exportTimeline(_:)), item)
            add("Переименовать", #selector(renameTimeline(_:)), item)
            menu.addItem(.separator())
            add("Удалить", #selector(delete(_:)), item)
        } else if let item = hitTest(world: w) {
            if let e = editingGroupID, groupOf(item.id)?.id != e { exitGroupEditing() }
            if !selection.contains(item.id) {
                selection = selectionUnit(for: item)
                noAnimation { updateOverlay() }
            }
            if isLocked(item) {
                add("Редактировать группу", #selector(editGroup(_:)), item)
                menu.addItem(.separator())
            }
            add("Копировать", #selector(copy(_:)), item)
            add("Вставить после клипа", #selector(paste(_:)), item)
            menu.addItem(.separator())
            add("Информация", #selector(showClipInfo(_:)), item)
            if item.state == .ready, item.audibleRange != nil || item.isAudio {
                add("Транскрибировать клип", #selector(transcribeMenuClip(_:)), item)
            }
            menu.addItem(.separator())
            if item.kind == .video, item.audibleRange != nil {
                add("Отделить аудио", #selector(detachAudio(_:)), item)
            }
            if mergePair() != nil {
                add("Объединить видео и аудио", #selector(mergeAudio(_:)), nil)
            }
            if (item.kind == .video && item.audibleRange != nil) || mergePair() != nil { menu.addItem(.separator()) }
            add("Сгруппировать", #selector(groupSelection(_:)), nil)
            if groups.contains(where: { !$0.members.isDisjoint(with: selection) }) {
                add("Разгруппировать", #selector(ungroupSelection(_:)), nil)
            }
            menu.addItem(.separator())
            add("Удалить", #selector(delete(_:)), item)
        } else {
            add("Вставить", #selector(paste(_:)), NSValue(point: w))
            add("Добавить timeline", #selector(addTimeline(_:)), NSValue(point: w))
            if !selection.isEmpty {
                menu.addItem(.separator())
                add("Сгруппировать выделенное", #selector(groupSelection(_:)), nil)
            }
        }
        return menu
    }

    @objc func transcribeMenuClip(_ sender: Any?) {
        guard let clip = targetItem(sender), !clip.isTimeline, clip.state == .ready else { return }
        let start = clip.sourceStart
        let dur = clip.duration
        let url = clip.url
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let out = try await WhisperModelManager.shared.transcribe(url: url, start: start, duration: dur)
                self.applySubtitles(out.segments, to: clip, matchingURL: nil)
            } catch {
                if let window = self.window {
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = "Не удалось транскрибировать клип"
                    alert.informativeText = (error as? MCPError)?.message ?? error.localizedDescription
                    alert.beginSheetModal(for: window, completionHandler: nil)
                }
            }
        }
    }

    private func applySubtitles(_ segments: [TranscriptSegment], to clip: CanvasItem?, matchingURL url: URL?) {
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
        recordUndo(snapshot(), name: "Удаление")
        for item in items where selection.contains(item.id) {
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

    @objc func newProject(_ sender: Any?) {
        stopPlayback()
        warmSequenceTask?.cancel()
        warmSequenceTask = nil
        cachedSequence = nil
        miniPlayer.detachAll()
        endRename(commit: false)
        for item in items { item.layer.removeFromSuperlayer() }
        for label in labels.values { label.removeFromSuperlayer() }
        labels.removeAll()
        items.removeAll()
        registry.removeAll()
        groups.removeAll()
        groupCounter = 0
        selection.removeAll()
        editingGroupID = nil
        hoveredID = nil
        hoveredEdge = nil
        playhead = nil
        currentProjectURL = nil
        window?.undoManager?.removeAllActions()
        window?.title = "Cutboard"
        scale = 1
        offset = CGPoint(x: bounds.midX, y: bounds.midY)
        addDefaultTimeline()
        applyCamera()
        noAnimation { updateOverlay() }
        updateHover()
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
        panel.nameFieldStringValue = "Проект.cutboard"
        panel.canCreateDirectories = true
        panel.title = "Сохранить проект"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            MainActor.assumeIsolated {
                self?.writeProject(to: url)
            }
        }
    }

    private func writeProject(to url: URL) {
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
                subtitles: item.subtitles.isEmpty ? nil : item.subtitles
            )
        }
        let savedGroups = groups.map {
            CutboardProjectFile.Group(
                id: $0.id,
                name: $0.name,
                members: $0.members.sorted { $0.uuidString < $1.uuidString },
                colorIndex: $0.colorIndex
            )
        }
        let project = CutboardProjectFile(
            frameRateTitle: ProjectSettings.shared.frameRate.title,
            hideClipNames: ProjectSettings.shared.hideClipNames,
            camera: CutboardProjectFile.Camera(
                scale: Double(scale),
                offsetX: Double(offset.x),
                offsetY: Double(offset.y)
            ),
            items: savedItems,
            groups: savedGroups
        )
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(project)
            try data.write(to: url, options: .atomic)
            currentProjectURL = url
            window?.title = url.deletingPathExtension().lastPathComponent
        } catch {
            if let window {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "Не удалось сохранить проект"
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
        panel.title = "Импортировать XML-файл (FCPXML)"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                self.layoutSubtreeIfNeeded()
                self.importFCPXMLInteractive(url, at: self.toWorld(self.viewCenter))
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

    /// Добавить файлы (видео, аудио или FCPXML из DaVinci Resolve) в центр текущего вида.
    func importVideos(_ urls: [URL]) {
        let fcpxml = urls.filter(isFCPXML)
        let videos = urls.filter(isVideo)
        guard !fcpxml.isEmpty || !videos.isEmpty else { return }
        layoutSubtreeIfNeeded()
        let center = toWorld(viewCenter)
        if !videos.isEmpty { addVideos(videos, at: center) }
        for (i, xmlURL) in fcpxml.enumerated() {
            let anchor = CGPoint(x: center.x, y: center.y + CGFloat(i) * Timeline.defaultClipHeight * 4)
            importFCPXMLInteractive(xmlURL, at: anchor)
        }
    }

    // MARK: - Items

    /// Клипы ставятся «дорожками» друг под другом: левый край — в точке `anchor`
    /// (начало на шкале времени), между дорожками — одна точка сетки.
    private func addVideos(_ urls: [URL], at anchor: CGPoint, after previous: CanvasItem? = nil) {
        let h = Timeline.defaultClipHeight * 1.5, gap = Timeline.secondWidth * 5 // место под шкалу, заголовок группы и имя файла
        let total = CGFloat(urls.count) * h + CGFloat(urls.count - 1) * gap
        var x = Timeline.snap(anchor.x)
        var y0 = Timeline.snap(anchor.y - total / 2)
        // Бросили рядом с концом клипа — ставим сразу после него на ту же дорожку.
        let reach = (clipSnapDistance * 2.5) / scale
        if let prev = previous ?? items.last(where: {
            abs(anchor.x - $0.frame.maxX) <= reach && anchor.y >= $0.frame.minY && anchor.y <= $0.frame.maxY
        }) {
            x = prev.frame.maxX
            y0 = prev.frame.minY
        }
        recordUndo(snapshot(), name: urls.count == 1 ? "Добавление клипа" : "Добавление клипов")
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

    private func itemDidLoad(_ item: CanvasItem) {
        guard items.contains(where: { $0 === item }) else { return }
        noAnimation { updateOverlay() }
        updateFilmstrips()
        updateHover()
    }

    private func item(with id: UUID) -> CanvasItem? {
        items.first { $0.id == id }
    }

    /// Сдвиг группы перемещаемых клипов с привязками:
    /// 1) начало группы прилипает к концу соседнего клипа, а конец — к началу
    ///    (клипы встают встык, даже если длительность не целая);
    /// 2) если прилипли к клипу, верх выравнивается по его дорожке;
    /// 3) иначе — привязка к точкам сетки.
    private func snappedMoveDelta(raw: CGSize, origins: [UUID: CGPoint], free: Bool) -> CGSize {
        let moving = items.filter { origins[$0.id] != nil }
        guard let first = moving.first else { return raw }
        let box = moving.dropFirst().reduce(CGRect(origin: origins[first.id]!, size: first.frame.size)) {
            $0.union(CGRect(origin: origins[$1.id]!, size: $1.frame.size))
        }
        let moved = box.offsetBy(dx: raw.width, dy: raw.height)

        // ⌘ — без магнитов, но начало всё равно попадает на границу кадра проекта.
        if free {
            noAnimation { snapGuide.isHidden = true }
            let fps = ProjectSettings.shared.frameRate.fps
            return CGSize(width: Timeline.snapToFrame(moved.minX, fps: fps) - box.minX, height: raw.height)
        }

        var dx = Timeline.snap(moved.minX) - box.minX
        var dy = Timeline.snap(moved.minY) - box.minY

        let t = clipSnapDistance / scale

        // Магниты по X и по Y ищутся независимо и срабатывают одновременно:
        // клип может встать встык к соседу слева и при этом лечь вплотную под клип сверху.
        // Из кандидатов каждой оси побеждает ближайший; нет магнита — остаётся сетка.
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
            // У блока Timeline клипы прилипают к его рабочей части — под полосой шкалы.
            let f = other.isTimeline ? timelineContentRect(other) : other.frame
            let nearRow = moved.maxY >= f.minY - f.height && moved.minY <= f.maxY + f.height
            let overlapX = moved.maxX > f.minX && moved.minX < f.maxX
            let nearX = moved.maxX >= f.minX - t && moved.minX <= f.maxX + t

            // X: встык после клипа / перед клипом (цепочка) и выравнивание начал/концов.
            if nearRow {
                offerX(moved.minX, f.maxX, f, chain: true)
                offerX(moved.maxX, f.minX, f, chain: true)
            }
            if !other.isTimeline, overlapX || nearX {
                offerX(moved.minX, f.minX, f, chain: false)
                offerX(moved.maxX, f.maxX, f, chain: false)
            }

            // Y: вплотную под / над клипом (слои) и та же дорожка (верх к верху).
            if overlapX, !other.isTimeline {
                offerY(moved.minY, f.maxY, f)
                offerY(moved.maxY, f.minY, f)
            }
            if nearX { offerY(moved.minY, f.minY, f) }
        }

        // Встали встык к клипу — верх тянется к его дорожке с более сильным магнитом
        // (если по Y нет более близкого кандидата, например слоя).
        if let x = bestX, x.chain {
            offerY(moved.minY, x.clip.minY, x.clip, limit: max(t * 3, Timeline.secondWidth * 2))
        }

        if let x = bestX { dx = x.dx }
        if let y = bestY { dy = y.dy }

        // Направляющие: вертикальная — для магнита по X, горизонтальная — по Y. Можно обе сразу.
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

    /// Край клипа рядом с курсором (экранные координаты): левый/правый — подрезка,
    /// верх/низ — высота. У совсем узких/низких на экране клипов края не ловим.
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
            if r.contains(p) { return nil } // курсор внутри верхнего клипа — не край
        }
        return nil
    }

    // MARK: - Trim

    /// Во время подрезки превью (или мини-плеер над курсором) показывает кадр на краю:
    /// новый первый кадр для левого края, новый последний — для правого.
    private func showTrimFrame(_ item: CanvasItem, edge: Edge, cursor: CGPoint) {
        let rate = ProjectSettings.shared.frameRate
        let oneFrame = 1 / rate.fps
        let isLeft = edge == .left
        let sourceTime = isLeft ? item.sourceStart : max(item.sourceStart, item.sourceStart + item.duration - oneFrame)
        miniPlayer.labelOverride = "\(isLeft ? "Начало" : "Конец") \(rate.timecode(sourceTime))"
            + " · длит. \(rate.timecode(item.duration))"
        miniPlayer.showFrame(item: item, sourceTime: sourceTime, cursor: cursor, bounds: bounds)
    }

    private func beginTrim(_ item: CanvasItem, edge: Edge) -> TrimState {
        // Старый отрезок в плеере больше не годится.
        if playingChain.contains(where: { $0 === item }) { stopPlayback() }
        miniPlayer.detach(itemID: item.id)

        let f = item.frame
        let sameRow = items.filter { $0 !== item && $0.frame.maxY > f.minY && $0.frame.minY < f.maxY }
        let prev = sameRow.filter { $0.frame.maxX <= f.minX + 0.01 }.map(\.frame.maxX).max() ?? -.greatestFiniteMagnitude
        let next = sameRow.filter { $0.frame.minX >= f.maxX - 0.01 }.map(\.frame.minX).min() ?? .greatestFiniteMagnitude
        return TrimState(itemID: item.id, edge: edge, sourceStart: item.sourceStart, duration: item.duration,
                         minX: f.minX, prevLimit: prev, nextLimit: next)
    }

    /// Двигаем край по кадрам проекта. Нельзя: короче одного кадра, за пределы файла
    /// и поверх соседнего клипа на той же дорожке. Рядом с краем соседа край прилипает к нему.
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
            var delta = Double((start - st.minX) / sw) // >0 — укорачиваем, <0 — удлиняем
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

    /// Верхний объект под точкой (последний добавленный рисуется сверху).
    private func hitTest(world p: CGPoint) -> CanvasItem? {
        items.last { $0.visualFrame.contains(p) }
    }

    // MARK: - Drag & drop

    private func contentType(_ url: URL) -> UTType? {
        guard url.isFileURL else { return nil }
        return (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType)
            ?? UTType(filenameExtension: url.pathExtension)
    }

    /// Видео или аудиофайл (mp3, wav, m4a, aiff…), который можно положить на канвас.
    private func isVideo(_ url: URL) -> Bool {
        guard let type = contentType(url) else { return false }
        return type.conforms(to: .movie) || type.conforms(to: .audio)
    }

    /// Только звук — станет аудиоклипом.
    private func isAudioFile(_ url: URL) -> Bool {
        guard let type = contentType(url) else { return false }
        return type.conforms(to: .audio) && !type.conforms(to: .movie)
    }

    /// Файл проекта FCPXML (DaVinci Resolve / Final Cut Pro).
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
        for (i, xmlURL) in fcpxml.enumerated() {
            let anchor = CGPoint(x: world.x, y: world.y + CGFloat(i) * Timeline.defaultClipHeight * 4)
            importFCPXMLInteractive(xmlURL, at: anchor)
        }
        window?.makeKeyAndOrderFront(nil)
        return true
    }


    // MARK: - Helpers

    private func noAnimation(_ body: () -> Void) {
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
                ? "Отменить: \(um!.undoActionName)" : "Отменить"
            return um?.canUndo == true && isIdle
        case #selector(redo(_:)):
            let um = window?.undoManager
            menuItem.title = (um?.canRedo == true && !(um?.redoActionName.isEmpty ?? true))
                ? "Повторить: \(um!.redoActionName)" : "Повторить"
            return um?.canRedo == true && isIdle
        case #selector(delete(_:)): return !selection.isEmpty
        case #selector(selectAll(_:)): return !items.isEmpty
        case #selector(copy(_:)): return !selection.isEmpty || menuItem.representedObject is CanvasItem
        case #selector(paste(_:)): return !videoURLs(from: NSPasteboard.general).isEmpty
        case #selector(showClipInfo(_:)): return targetItem(menuItem).map { !$0.isTimeline } ?? false
        case #selector(exportTimeline(_:)): return targetBlock(menuItem) != nil
        case #selector(groupSelection(_:)): return !selection.isEmpty
        case #selector(detachAudio(_:)):
            return targetItem(menuItem).map { $0.kind == .video && $0.audibleRange != nil } ?? false
        case #selector(mergeAudio(_:)): return mergePair() != nil
        case #selector(ungroupSelection(_:)): return groups.contains { !$0.members.isDisjoint(with: selection) }
        case #selector(togglePreview(_:)):
            menuItem.state = isPreviewVisible ? .on : .off
            return true
        default: return true
        }
    }
}

// MARK: - MCP API

extension CanvasView {
    func handleMCPTool(name: String, args: [String: Any]) async -> Result<[String: Any], MCPError> {
        switch name {
        case "get_state":
            return .success(mcpState())

        case "import_media":
            guard let rawPaths = args["paths"] as? [String], !rawPaths.isEmpty else {
                return .failure(.init(message: "Параметр 'paths' должен быть непустым массивом путей."))
            }
            var urls: [URL] = []
            for p in rawPaths {
                let u = URL(fileURLWithPath: p)
                guard FileManager.default.fileExists(atPath: u.path) else {
                    return .failure(.init(message: "Файл не найден: \(p)"))
                }
                guard isVideo(u) else {
                    return .failure(.init(message: "Неподдерживаемый формат файла: \(p)"))
                }
                urls.append(u)
            }

            let h = Timeline.defaultClipHeight * 1.5
            let gap = Timeline.secondWidth * 5
            let total = CGFloat(urls.count) * h + CGFloat(urls.count - 1) * gap

            var x: CGFloat
            var y0: CGFloat

            if let tlID = args["timeline_id"] as? String {
                guard let uuid = UUID(uuidString: tlID),
                      let block = item(with: uuid), block.isTimeline else {
                    return .failure(.init(message: "Блок Timeline не найден: \(tlID)"))
                }
                x = block.frame.maxX
                y0 = block.frame.minY
            } else if let afterID = args["after_item_id"] as? String {
                guard let uuid = UUID(uuidString: afterID),
                      let prev = item(with: uuid) else {
                    return .failure(.init(message: "Клип не найден: \(afterID)"))
                }
                x = prev.frame.maxX
                y0 = prev.frame.minY
            } else {
                let anchorX = (args["x"] as? Double).map { CGFloat($0) } ?? toWorld(viewCenter).x
                let anchorY = (args["y"] as? Double).map { CGFloat($0) } ?? toWorld(viewCenter).y
                x = Timeline.snap(anchorX)
                y0 = Timeline.snap(anchorY - total / 2)
            }

            recordUndo(snapshot(), name: urls.count == 1 ? "Добавление клипа" : "Добавление клипов")
            var created: [CanvasItem] = []
            var newIDs: Set<UUID> = []
            for (i, url) in urls.enumerated() {
                let origin = CGPoint(x: x, y: y0 + CGFloat(i) * (h + gap))
                let item = isAudioFile(url) ? CanvasItem(audioFileAt: url, origin: origin) : CanvasItem(url: url, origin: origin)
                registry[item.id] = item
                items.append(item)
                created.append(item)
                newIDs.insert(item.id)
                noAnimation { worldLayer.addSublayer(item.layer) }
            }
            for item in created {
                await item.load()
                itemDidLoad(item)
            }
            selection = newIDs
            noAnimation { updateOverlay() }
            updateFilmstrips()
            updateHover()
            return .success(["items": created.map { mcpItem($0) }])

        case "import_fcpxml":
            guard let path = args["path"] as? String, !path.isEmpty else {
                return .failure(.init(message: "Параметр 'path' обязателен."))
            }
            let url = URL(fileURLWithPath: path)
            guard FileManager.default.fileExists(atPath: url.path) else {
                return .failure(.init(message: "Файл не найден: \(path)"))
            }
            let anchor: CGPoint?
            if let x = args["x"] as? Double {
                anchor = CGPoint(x: x, y: (args["y"] as? Double) ?? Double(toWorld(viewCenter).y))
            } else {
                anchor = nil
            }
            let applyFR = args["apply_frame_rate"] as? Bool ?? true
            return await importFCPXML(url, at: anchor, applyFrameRate: applyFR)

        case "add_timeline":
            let size = CanvasItem.timelineSize
            let center = toWorld(viewCenter)
            let cx = (args["x"] as? Double).map { CGFloat($0) } ?? center.x
            let cy = (args["y"] as? Double).map { CGFloat($0) } ?? center.y
            recordUndo(snapshot(), name: "Добавление timeline")
            let block = CanvasItem(timelineAt: Timeline.snap(CGPoint(x: cx - size.width / 2, y: cy - size.height / 2)))
            if let title = args["title"] as? String, !title.trimmingCharacters(in: .whitespaces).isEmpty {
                block.title = title
            }
            registry[block.id] = block
            items.append(block)
            noAnimation { worldLayer.addSublayer(block.layer) }
            selection = [block.id]
            noAnimation { updateOverlay() }
            return .success(["timeline": mcpItem(block)])

        case "rename_timeline":
            guard let idStr = args["id"] as? String, let uuid = UUID(uuidString: idStr),
                  let block = item(with: uuid), block.isTimeline else {
                return .failure(.init(message: "Блок Timeline не найден."))
            }
            guard let title = args["title"] as? String else {
                return .failure(.init(message: "Параметр 'title' обязателен."))
            }
            recordUndo(snapshot(), name: "Переименование timeline")
            block.title = title
            noAnimation { updateOverlay() }
            return .success(["timeline": mcpItem(block)])

        case "move_items":
            guard let rawIDs = args["ids"] as? [String], !rawIDs.isEmpty else {
                return .failure(.init(message: "Параметр 'ids' должен быть непустым массивом UUID."))
            }
            let targets = rawIDs.compactMap { UUID(uuidString: $0) }.compactMap { item(with: $0) }
            guard !targets.isEmpty else {
                return .failure(.init(message: "Не найдено ни одного объекта по указанным ID."))
            }
            let snapToGrid = args["snap_to_grid"] as? Bool ?? false
            recordUndo(snapshot(), name: "Перемещение")

            if let absX = args["x"] as? Double {
                let first = targets[0]
                let targetX = CGFloat(absX)
                let targetY = (args["y"] as? Double).map { CGFloat($0) } ?? first.frame.minY
                let newFirst = snapToGrid ? Timeline.snap(CGPoint(x: targetX, y: targetY)) : CGPoint(x: targetX, y: targetY)
                let dx = newFirst.x - first.frame.minX
                let dy = newFirst.y - first.frame.minY
                for t in targets {
                    t.frame.origin = CGPoint(x: t.frame.minX + dx, y: t.frame.minY + dy)
                }
            } else {
                let dx = CGFloat(args["dx"] as? Double ?? 0)
                let dy = CGFloat(args["dy"] as? Double ?? 0)
                for t in targets {
                    let next = CGPoint(x: t.frame.minX + dx, y: t.frame.minY + dy)
                    t.frame.origin = snapToGrid ? Timeline.snap(next) : next
                }
            }
            noAnimation { updateOverlay() }
            updateFilmstrips()
            updateHover()
            return .success(["items": targets.map { mcpItem($0) }])

        case "split_clip":
            guard let idStr = args["id"] as? String, let uuid = UUID(uuidString: idStr),
                  let clip = item(with: uuid), clip.state == .ready else {
                return .failure(.init(message: "Клип не найден или не готов."))
            }
            guard let atSec = args["at_seconds"] as? Double else {
                return .failure(.init(message: "Параметр 'at_seconds' обязателен."))
            }
            let rate = ProjectSettings.shared.frameRate
            let t = rate.quantize(atSec)
            let oneFrame = 1 / rate.fps
            guard t >= oneFrame - 1e-6, clip.duration - t >= oneFrame - 1e-6 else {
                return .failure(.init(message: "Точка разреза должна быть минимум на 1 кадр от краёв клипа (длительность: \(clip.duration)с)."))
            }
            stopPlayback()
            miniPlayer.detach(itemID: clip.id)
            let undoState = snapshot()
            guard let right = clip.split(at: t),
                  let idx = items.firstIndex(where: { $0 === clip }) else {
                return .failure(.init(message: "Не удалось разрезать клип."))
            }
            items.insert(right, at: idx + 1)
            registry[right.id] = right
            recordUndo(undoState, name: "Разрез")
            for i in groups.indices where groups[i].members.contains(clip.id) { groups[i].members.insert(right.id) }
            noAnimation { worldLayer.insertSublayer(right.layer, above: clip.layer) }
            selection = [right.id]
            playhead = (right.id, 0)
            noAnimation { updateOverlay() }
            updateFilmstrips()
            updateHover()
            return .success(["left": mcpItem(clip), "right": mcpItem(right)])

        case "trim_clip":
            guard let idStr = args["id"] as? String, let uuid = UUID(uuidString: idStr),
                  let clip = item(with: uuid), clip.state == .ready else {
                return .failure(.init(message: "Клип не найден или не готов."))
            }
            let minDur = 1 / ProjectSettings.shared.frameRate.fps
            var newStart = args["source_start"] as? Double ?? clip.sourceStart
            newStart = max(0, min(newStart, max(0, clip.fileDuration - minDur)))
            var newDur = args["duration"] as? Double ?? clip.duration
            newDur = max(minDur, min(newDur, max(minDur, clip.fileDuration - newStart)))
            let newMinX = (args["x"] as? Double).map { CGFloat($0) } ?? clip.frame.minX

            recordUndo(snapshot(), name: "Подрезка")
            stopPlayback()
            miniPlayer.detach(itemID: clip.id)
            clip.trim(sourceStart: newStart, duration: newDur, minX: newMinX)
            noAnimation { updateOverlay() }
            updateFilmstrips()
            updateHover()
            return .success(["item": mcpItem(clip)])

        case "delete_items":
            guard let rawIDs = args["ids"] as? [String], !rawIDs.isEmpty else {
                return .failure(.init(message: "Параметр 'ids' должен быть непустым массивом UUID."))
            }
            let ids = Set(rawIDs.compactMap { UUID(uuidString: $0) })
            let existing = items.filter { ids.contains($0.id) }
            guard !existing.isEmpty else {
                return .failure(.init(message: "Объекты не найдены."))
            }
            selection = Set(existing.map(\.id))
            delete(nil)
            return .success(["deleted_ids": existing.map { $0.id.uuidString }])

        case "select_items":
            guard let rawIDs = args["ids"] as? [String] else {
                return .failure(.init(message: "Параметр 'ids' должен быть массивом UUID."))
            }
            let valid = Set(rawIDs.compactMap { UUID(uuidString: $0) }.filter { id in items.contains { $0.id == id } })
            selection = valid
            noAnimation { updateOverlay() }
            return .success(["selection": valid.map { $0.uuidString }.sorted()])

        case "detach_audio":
            guard let idStr = args["id"] as? String, let uuid = UUID(uuidString: idStr),
                  let video = item(with: uuid), video.kind == .video else {
                return .failure(.init(message: "Видеоклип не найден."))
            }
            guard video.audibleRange != nil else {
                return .failure(.init(message: "У видеоклипа нет звуковой дорожки."))
            }
            selection = [video.id]
            detachAudio(nil)
            let createdAudio = selection.compactMap { item(with: $0) }.first
            return .success([
                "video": mcpItem(video),
                "audio": createdAudio.map { mcpItem($0) } ?? NSNull(),
            ])

        case "merge_audio":
            guard let vidStr = args["video_id"] as? String, let vidUUID = UUID(uuidString: vidStr),
                  let audStr = args["audio_id"] as? String, let audUUID = UUID(uuidString: audStr),
                  let video = item(with: vidUUID), video.kind == .video, video.state == .ready,
                  let audio = item(with: audUUID), audio.kind == .audio, audio.state == .ready else {
                return .failure(.init(message: "Укажите корректные video_id и audio_id."))
            }
            guard video.audibleRange == nil else {
                return .failure(.init(message: "У видеоклипа уже есть звук."))
            }
            selection = [video.id, audio.id]
            mergeAudio(nil)
            return .success(["video": mcpItem(video)])

        case "group_items":
            guard let rawIDs = args["ids"] as? [String], !rawIDs.isEmpty else {
                return .failure(.init(message: "Параметр 'ids' должен быть непустым массивом UUID."))
            }
            let valid = Set(rawIDs.compactMap { UUID(uuidString: $0) }.filter { item(with: $0)?.isTimeline == false })
            guard !valid.isEmpty else {
                return .failure(.init(message: "Нет подходящих клипов для группировки."))
            }
            selection = valid
            groupSelection(nil)
            if let customName = args["name"] as? String, !customName.isEmpty, let idx = groups.indices.last {
                groups[idx].name = customName
                noAnimation { updateOverlay() }
            }
            let group = groups.last.map { ["id": $0.id.uuidString, "name": $0.name, "members": $0.members.map(\.uuidString).sorted()] }
            return .success(["group": group ?? NSNull()])

        case "ungroup_items":
            guard let rawIDs = args["ids"] as? [String], !rawIDs.isEmpty else {
                return .failure(.init(message: "Параметр 'ids' должен быть непустым массивом UUID."))
            }
            let ids = Set(rawIDs.compactMap { UUID(uuidString: $0) })
            let undoState = snapshot()
            let before = groups.count
            groups.removeAll { ids.contains($0.id) || !$0.members.isDisjoint(with: ids) }
            let removed = before - groups.count
            if removed > 0 { recordUndo(undoState, name: "Разгруппировка") }
            dropStaleEditing()
            noAnimation { updateOverlay() }
            return .success(["ungrouped_count": removed])

        case "set_project_settings":
            if let frTitle = args["frame_rate"] as? String {
                guard let fr = FrameRate.all.first(where: { $0.title == frTitle }) else {
                    return .failure(.init(message: "Неизвестная частота кадров: \(frTitle)"))
                }
                ProjectSettings.shared.frameRate = fr
            }
            if let hide = args["hide_clip_names"] as? Bool {
                ProjectSettings.shared.hideClipNames = hide
            }
            if let showSubs = args["show_subtitles"] as? Bool {
                ProjectSettings.shared.showSubtitles = showSubs
            }
            return .success([
                "frame_rate": ProjectSettings.shared.frameRate.title,
                "fps": ProjectSettings.shared.frameRate.fps,
                "hide_clip_names": ProjectSettings.shared.hideClipNames,
                "show_subtitles": ProjectSettings.shared.showSubtitles,
            ])

        case "export_timeline":
            guard let outPath = args["output_path"] as? String, !outPath.isEmpty else {
                return .failure(.init(message: "Параметр 'output_path' обязателен."))
            }
            let block: CanvasItem?
            if let tlID = args["timeline_id"] as? String, let uuid = UUID(uuidString: tlID) {
                block = item(with: uuid).flatMap { $0.isTimeline ? $0 : nil }
            } else {
                block = targetBlock(nil)
            }
            guard let timeline = block else {
                return .failure(.init(message: "Блок Timeline не найден."))
            }
            let x0 = timeline.frame.maxX
            let sw = Timeline.secondWidth
            let clips = attachedClips(to: timeline).filter { $0.frame.maxX > x0 + 0.01 }
            guard !clips.isEmpty else {
                return .failure(.init(message: "К блоку Timeline '\(timeline.name)' не прикреплено видео."))
            }
            stopPlayback()
            let layers = clips.map {
                SequenceBuilder.Layer(item: $0, start: Double(($0.frame.minX - x0) / sw), order: $0.frame.minY)
            }
            let outURL = URL(fileURLWithPath: outPath)
            let result = await TimelineExporter.exportHeadless(
                layers: layers, fps: ProjectSettings.shared.frameRate.fps, to: outURL
            )
            switch result {
            case .success(let duration):
                return .success([
                    "output_path": outURL.path,
                    "timeline_id": timeline.id.uuidString,
                    "timeline_name": timeline.name,
                    "duration_seconds": duration,
                    "clip_count": clips.count,
                ])
            case .failure(let err):
                return .failure(err)
            }

        case "undo":
            guard let um = window?.undoManager, um.canUndo, isIdle else {
                return .failure(.init(message: "Нечего отменять."))
            }
            let actionName = um.undoActionName
            um.undo()
            return .success(["undone": actionName])

        case "redo":
            guard let um = window?.undoManager, um.canRedo, isIdle else {
                return .failure(.init(message: "Нечего повторять."))
            }
            let actionName = um.redoActionName
            um.redo()
            return .success(["redone": actionName])

        case "list_whisper_models":
            let mgr = WhisperModelManager.shared
            let models: [[String: Any]] = WhisperModelSpec.all.map { spec in
                [
                    "id": spec.id,
                    "title": spec.title,
                    "size": spec.sizeLabel,
                    "note": spec.note,
                    "downloaded": mgr.isDownloaded(spec.id),
                    "selected": mgr.selectedModelID == spec.id,
                ]
            }
            return .success([
                "selected_model_id": mgr.selectedModelID,
                "selected_language": mgr.selectedLanguageCode,
                "downloading_model_id": mgr.downloadingModelID ?? NSNull(),
                "download_progress": mgr.downloadProgress,
                "models_dir": mgr.modelsBaseURL.path,
                "models": models,
            ])

        case "download_whisper_model":
            let mgr = WhisperModelManager.shared
            let targetID = (args["model_id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? mgr.selectedModelID
            let shouldSelect = args["select"] as? Bool ?? true
            do {
                let folder = try await mgr.download(modelID: targetID)
                if shouldSelect, WhisperModelSpec.all.contains(where: { $0.id == targetID }) {
                    mgr.selectedModelID = targetID
                }
                return .success([
                    "model_id": targetID,
                    "folder": folder.path,
                    "selected": mgr.selectedModelID == targetID,
                ])
            } catch let err as MCPError {
                return .failure(err)
            } catch {
                return .failure(.init(message: "Ошибка скачивания модели: \(error.localizedDescription)"))
            }

        case "transcribe_clip":
            let url: URL
            var targetClip: CanvasItem? = nil
            var startSec: Double? = nil
            var durSec: Double? = nil
            if let idStr = args["id"] as? String, !idStr.isEmpty {
                guard let uuid = UUID(uuidString: idStr),
                      let clip = item(with: uuid), !clip.isTimeline else {
                    return .failure(.init(message: "Клип не найден: \(idStr)"))
                }
                targetClip = clip
                url = clip.url
                if clip.state == .ready, clip.duration > 0 {
                    startSec = clip.sourceStart
                    durSec = clip.duration
                }
            } else if let path = args["path"] as? String, !path.isEmpty {
                url = URL(fileURLWithPath: path)
            } else {
                return .failure(.init(message: "Укажите 'id' клипа или 'path' к файлу."))
            }
            guard FileManager.default.fileExists(atPath: url.path) else {
                return .failure(.init(message: "Файл не найден: \(url.path)"))
            }
            let language = args["language"] as? String
            let modelID = args["model_id"] as? String
            let autoDownload = args["auto_download"] as? Bool ?? false
            do {
                let out = try await WhisperModelManager.shared.transcribe(
                    url: url,
                    start: startSec,
                    duration: durSec,
                    language: language,
                    modelID: modelID,
                    autoDownload: autoDownload
                )
                applySubtitles(out.segments, to: targetClip, matchingURL: targetClip == nil ? url : nil)
                return .success([
                    "model": out.model,
                    "language": out.language,
                    "text": out.text,
                    "subtitles_applied": true,
                    "segments": out.segments.map { ["start": $0.start, "end": $0.end, "text": $0.text] },
                ])
            } catch let err as MCPError {
                return .failure(err)
            } catch {
                return .failure(.init(message: "Ошибка транскрипции: \(error.localizedDescription)"))
            }

        case "render_contact_sheet":
            let url: URL
            var startSec: Double = 0
            var durSec: Double? = nil
            if let idStr = args["id"] as? String, !idStr.isEmpty {
                guard let uuid = UUID(uuidString: idStr),
                      let clip = item(with: uuid), !clip.isTimeline, clip.kind == .video else {
                    return .failure(.init(message: "Видеоклип не найден: \(idStr)"))
                }
                url = clip.url
                if clip.state == .ready, clip.duration > 0 {
                    startSec = clip.sourceStart
                    durSec = clip.duration
                }
            } else if let path = args["path"] as? String, !path.isEmpty {
                url = URL(fileURLWithPath: path)
            } else {
                return .failure(.init(message: "Укажите 'id' видеоклипа или 'path' к видеофайлу."))
            }
            guard FileManager.default.fileExists(atPath: url.path) else {
                return .failure(.init(message: "Файл не найден: \(url.path)"))
            }
            let frameCount = (args["frame_count"] as? Int) ?? (args["frame_count"] as? Double).map(Int.init) ?? 6
            let tileWidth = (args["tile_width"] as? Int) ?? (args["tile_width"] as? Double).map(Int.init) ?? 320
            let columns = (args["columns"] as? Int) ?? (args["columns"] as? Double).map(Int.init) ?? 3
            let outputPath = args["output_path"] as? String
            do {
                let out = try await ContactSheetRenderer.render(
                    url: url,
                    start: startSec,
                    duration: durSec,
                    frameCount: frameCount,
                    tileWidth: tileWidth,
                    columns: columns,
                    outputPath: outputPath
                )
                return .success([
                    "output_path": out.outputPath,
                    "width": out.width,
                    "height": out.height,
                    "frame_count": out.frameCount,
                    "timestamps": out.timestamps,
                ])
            } catch let err as MCPError {
                return .failure(err)
            } catch {
                return .failure(.init(message: "Ошибка создания контакт-листа: \(error.localizedDescription)"))
            }

        case "zoom_to_fit":
            zoomToFit(nil)
            return .success(["scale": Double(scale), "offset": ["x": Double(offset.x), "y": Double(offset.y)]])

        default:
            return .failure(.init(message: "Неизвестный инструмент: \(name)"))
        }
    }

    private func mcpItem(_ item: CanvasItem) -> [String: Any] {
        let kind: String
        if item.isTimeline { kind = "timeline" }
        else if item.isAudio { kind = "audio" }
        else { kind = "video" }

        let state: String
        switch item.state {
        case .loading: state = "loading"
        case .ready: state = "ready"
        case .failed: state = "failed"
        case .block: state = "block"
        }

        var dict: [String: Any] = [
            "id": item.id.uuidString,
            "kind": kind,
            "name": item.name,
            "state": state,
            "frame": [
                "x": Double(item.frame.minX),
                "y": Double(item.frame.minY),
                "width": Double(item.frame.width),
                "height": Double(item.frame.height),
                "max_x": Double(item.frame.maxX),
                "max_y": Double(item.frame.maxY),
            ],
        ]
        if !item.isTimeline {
            dict["url"] = item.url.path
            dict["source_start_seconds"] = item.sourceStart
            dict["duration_seconds"] = item.duration
            dict["file_duration_seconds"] = item.fileDuration
            dict["aspect"] = Double(item.aspect)
            dict["has_audio"] = item.audibleRange != nil
            dict["subtitles_count"] = item.subtitles.count
        } else {
            let x0 = item.frame.maxX
            let attached = attachedClips(to: item).filter { $0.frame.maxX > x0 + 0.01 }
            let total = attached.map { Double(($0.frame.maxX - x0) / Timeline.secondWidth) }.max() ?? 0
            dict["attached_clip_ids"] = attached.map { $0.id.uuidString }
            dict["total_duration_seconds"] = total
        }
        return dict
    }

    private func mcpState() -> [String: Any] {
        let settings = ProjectSettings.shared
        var dict: [String: Any] = [
            "settings": [
                "frame_rate": settings.frameRate.title,
                "fps": settings.frameRate.fps,
                "hide_clip_names": settings.hideClipNames,
                "show_subtitles": settings.showSubtitles,
                "second_width_world_units": Double(Timeline.secondWidth),
            ],
            "camera": [
                "scale": Double(scale),
                "offset_x": Double(offset.x),
                "offset_y": Double(offset.y),
            ],
            "items": items.map { mcpItem($0) },
            "groups": groups.map {
                [
                    "id": $0.id.uuidString,
                    "name": $0.name,
                    "color_index": $0.colorIndex,
                    "members": $0.members.map(\.uuidString).sorted(),
                ]
            },
            "selection": selection.map(\.uuidString).sorted(),
            "can_undo": window?.undoManager?.canUndo ?? false,
            "can_redo": window?.undoManager?.canRedo ?? false,
        ]
        if let ph = playhead {
            dict["playhead"] = ["item_id": ph.itemID.uuidString, "time_seconds": ph.time]
        }
        return dict
    }

    // MARK: - FCPXML Import (DaVinci Resolve / Final Cut Pro)

    private func importFCPXMLInteractive(_ url: URL, at anchor: CGPoint) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.importFCPXML(url, at: anchor, applyFrameRate: true)
            switch result {
            case .success(let info):
                let missing = (info["missing_files"] as? [String]) ?? []
                if !missing.isEmpty, let window = self.window {
                    let alert = NSAlert()
                    alert.alertStyle = .informational
                    alert.messageText = "FCPXML импортирован, но часть файлов не найдена"
                    let imported = info["imported_count"] as? Int ?? 0
                    let preview = missing.prefix(6).joined(separator: "\n")
                    let tail = missing.count > 6 ? "\n…и ещё \(missing.count - 6)" : ""
                    alert.informativeText = "Загружено клипов: \(imported). Не найдено на диске: \(missing.count).\n\n\(preview)\(tail)"
                    alert.beginSheetModal(for: window, completionHandler: nil)
                }
            case .failure(let err):
                if let window = self.window {
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = "Не удалось импортировать FCPXML"
                    alert.informativeText = err.message
                    alert.beginSheetModal(for: window, completionHandler: nil)
                }
            }
        }
    }

    func importFCPXML(_ url: URL, at anchor: CGPoint?, applyFrameRate: Bool = true) async -> Result<[String: Any], MCPError> {
        let project: FCPXMLProject
        do {
            project = try FCPXMLImporter.parse(url: url)
        } catch {
            return .failure(.init(message: "Ошибка разбора FCPXML: \(error.localizedDescription)"))
        }

        if applyFrameRate, let rate = project.frameRate {
            ProjectSettings.shared.frameRate = rate
        }

        let size = CanvasItem.timelineSize
        let center = anchor ?? toWorld(viewCenter)
        recordUndo(snapshot(), name: "Импорт FCPXML")

        let blockOrigin = Timeline.snap(CGPoint(x: center.x - size.width / 2, y: center.y - size.height / 2))
        let block = CanvasItem(timelineAt: blockOrigin)
        block.title = project.name
        registry[block.id] = block
        items.append(block)
        noAnimation { worldLayer.addSublayer(block.layer) }

        let x0 = block.frame.maxX
        let trackSpacing = Timeline.defaultClipHeight * 1.5 + Timeline.secondWidth * 5
        var created: [CanvasItem] = []
        var missingFiles: [String] = []
        var missingSeen: Set<String> = []
        var newIDs: Set<UUID> = [block.id]

        var pendingLoad: [(item: CanvasItem, clip: FCPXMLClip, clipX: CGFloat)] = []
        for clip in project.clips {
            let path = clip.url.path
            guard FileManager.default.fileExists(atPath: path) else {
                if missingSeen.insert(path).inserted { missingFiles.append(path) }
                continue
            }

            let clipX = x0 + Timeline.width(forSeconds: clip.offset)
            let clipY = block.frame.minY - CGFloat(clip.lane) * trackSpacing
            let origin = CGPoint(x: clipX, y: clipY)
            let item = clip.isAudioOnly
                ? CanvasItem(audioFileAt: clip.url, origin: origin)
                : CanvasItem(url: clip.url, origin: origin)
            registry[item.id] = item
            items.append(item)
            created.append(item)
            newIDs.insert(item.id)
            noAnimation { worldLayer.addSublayer(item.layer) }
            pendingLoad.append((item, clip, clipX))
        }

        // Грузим только метаданные (без синхронного декодирования 70+ постеров —
        // видимые кадры ленты подгрузятся сами через updateFilmstrips()).
        for entry in pendingLoad {
            await entry.item.load(skipPoster: true)
            if entry.item.state == .ready {
                let minDur = 1.0 / ProjectSettings.shared.frameRate.fps
                let start = max(0, min(entry.clip.sourceStart, max(0, entry.item.fileDuration - minDur)))
                let dur = max(minDur, min(entry.clip.duration, max(minDur, entry.item.fileDuration - start)))
                entry.item.trim(sourceStart: start, duration: dur, minX: entry.clipX)
            }
        }

        selection = newIDs
        noAnimation { updateOverlay() }
        updateFilmstrips()
        updateHover()

        return .success([
            "timeline": mcpItem(block),
            "project_name": project.name,
            "frame_rate": project.frameRate?.title ?? ProjectSettings.shared.frameRate.title,
            "total_clips_in_xml": project.clips.count,
            "imported_count": created.count,
            "missing_files": missingFiles,
            "total_duration_seconds": project.totalDuration,
        ])
    }
}
