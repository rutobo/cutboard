import AppKit
import AVFoundation

/// Видео-объект на канвасе. Хранит только метаданные и миниатюры —
/// сам файл остаётся на диске и декодируется по требованию (мини-плеером).
///
/// Вдоль клипа идёт лента кадров: плитки высотой с клип и в пропорциях видео,
/// каждая показывает кадр в момент своего левого края. Плиток тем больше,
/// чем ниже клип, — так плотностью ленты управляет высота клипа.
@MainActor
final class CanvasItem {
    /// `block` — не видео, а служебный блок «Timeline» (к нему справа цепляется дорожка для экспорта).
    /// Все клиповые функции требуют `.ready`, поэтому блок они пропускают.
    enum State { case loading, ready, failed, block }

    let id = UUID()
    let url: URL
    let asset: AVURLAsset
    let layer = CALayer()

    /// Положение и размер в мировых координатах канваса.
    var frame: CGRect {
        didSet {
            syncLayer()
            if frame.size != oldValue.size { relayout() }
        }
    }
    private(set) var state: State = .loading
    /// Длительность клипа на канвасе (после razor cut — длина куска).
    private(set) var duration: Double = 0
    /// С какого места файла начинается клип, в секундах.
    private(set) var sourceStart: Double = 0
    /// Полная длительность файла — предел, до которого клип можно удлинить.
    private(set) var fileDuration: Double = 0
    private(set) var aspect: CGFloat = 16.0 / 9.0

    /// Видео или отделённое аудио.
    enum Kind { case video, audio }
    private(set) var kind: Kind = .video
    var isAudio: Bool { kind == .audio }

    /// Звук клипа. У видео — по умолчанию его собственная дорожка (nil, если звука нет
    /// или он отделён). У аудиоклипа — всегда есть.
    var audio: LinkedAudio?

    /// Субтитры (таймкоды в секундах исходного файла — сохраняют синхронизацию при разрезе и подрезке).
    var subtitles: [TranscriptSegment] = []

    /// Текст субтитра для момента `localTime` (секунды от начала клипа).
    func subtitleText(atClipTime localTime: Double) -> String? {
        guard !subtitles.isEmpty else { return nil }
        let t = sourceStart + localTime
        return subtitles.first(where: { t >= $0.start - 0.05 && t <= $0.end + 0.05 })?.text
    }

    /// Отрезок клипа (секунды клипа), где звук реально есть.
    var audibleRange: ClosedRange<Double>? {
        guard let a = audio else { return nil }
        let a0 = max(0, a.rangeStart - a.zero), a1 = min(duration, a.rangeEnd - a.zero)
        return a1 > a0 + 1e-4 ? a0...a1 : nil
    }

    // Слои аудиополосы: фон и волна.
    private let audioBackground = CALayer()
    private let waveLayer = CAShapeLayer()
    private let videoBackground = CALayer()

    var name: String {
        if isTimeline { return title }
        return isAudio ? "♪ " + url.lastPathComponent : url.lastPathComponent
    }
    /// Название блока Timeline (переименовывается двойным кликом).
    var title = "Timeline"
    /// Блок Timeline подогнан по высоте под прикреплённую дорожку.
    var timelineAutoSized = false
    /// Насколько блок визуально выше своей рамки (мир): канвас задаёт так, чтобы верх блока
    /// был вровень с верхом шкалы дорожки при любом зуме.
    var visualTopExtension: CGFloat = 0 {
        didSet { if abs(visualTopExtension - oldValue) > 0.0001 { syncLayer() } }
    }
    /// Рамка с учётом визуального продолжения вверх (для отрисовки, выделения и попадания мышью).
    var visualFrame: CGRect {
        CGRect(x: frame.minX, y: frame.minY - visualTopExtension,
               width: frame.width, height: frame.height + visualTopExtension)
    }
    var isTimeline: Bool { state == .block }

    /// Размер блока Timeline: высота обычного клипа (кадр 16:9), ширина — 11 точек сетки.
    static let timelineSize = CGSize(width: Timeline.width(forSeconds: 11), height: Timeline.defaultClipHeight)

    /// Чёрный блок «Timeline». Подпись рисует канвас.
    init(timelineAt origin: CGPoint) {
        url = URL(string: "timeline://block")!
        asset = AVURLAsset(url: url) // не загружается — только заглушка
        frame = CGRect(origin: origin, size: Self.timelineSize)
        state = .block
        setupLayer()
        layer.backgroundColor = NSColor.black.cgColor
        syncLayer()
    }

    // MARK: Filmstrip state

    private var poster: CGImage?
    private var tiles: [CALayer] = []
    private var tileKeys: [Int64] = []          // время кадра плитки в файле, мс
    private var thumbs: [Int64: CGImage] = [:]
    private var thumbOrder: [Int64] = []        // порядок загрузки — для вытеснения
    private var pending: [Int64] = []
    private var worker: Task<Void, Never>?
    private var visibleKeys: Set<Int64> = []

    /// Сколько миниатюр держим в памяти на клип.
    private static let thumbBudget = 100
    /// Больше плиток на клип не делаем — плитки становятся шире и кадр обрезается.
    private static let maxTiles = 400

    private lazy var stripGenerator: AVAssetImageGenerator = {
        let g = AVAssetImageGenerator(asset: asset)
        g.appliesPreferredTrackTransform = true
        g.maximumSize = CGSize(width: 480, height: 200)
        // Небольшой допуск: декодер может взять ближайший ключевой кадр — это сильно быстрее.
        g.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 10)
        g.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 10)
        return g
    }()

    /// - Parameter origin: левый верхний угол; левый край — начало клипа на шкале времени.
    init(url: URL, origin: CGPoint) {
        self.url = url
        self.asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        // Пока длительность неизвестна — заглушка на 10 секунд.
        self.frame = CGRect(origin: origin,
                            size: CGSize(width: Timeline.width(forSeconds: 10), height: Timeline.defaultClipHeight))
        setupLayer()
        syncLayer()
    }

    /// Аудиофайл (mp3, wav, m4a…) — сразу аудиоклип. Длительность узнаётся в `load()`.
    init(audioFileAt url: URL, origin: CGPoint) {
        self.url = url
        self.asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        self.frame = CGRect(origin: origin,
                            size: CGSize(width: Timeline.width(forSeconds: 10), height: Timeline.secondWidth * 3))
        kind = .audio
        setupLayer()
        styleAsAudio()
        syncLayer()
    }

    /// Кусок уже загруженного клипа (для razor cut): тот же файл и asset, другой отрезок.
    private init(pieceOf parent: CanvasItem, sourceStart: Double, duration: Double, frame: CGRect) {
        url = parent.url
        asset = parent.asset
        self.frame = frame
        self.sourceStart = sourceStart
        self.duration = duration
        fileDuration = parent.fileDuration
        aspect = parent.aspect
        state = parent.state
        poster = parent.poster
        // Миниатюры привязаны ко времени в файле — у кусков одного файла они общие.
        thumbs = parent.thumbs
        thumbOrder = parent.thumbOrder
        kind = parent.kind
        // Звук правого куска — тот же, но момент 0 сдвинут на место разреза.
        audio = parent.audio?.shifted(by: sourceStart - parent.sourceStart)
        subtitles = parent.subtitles
        setupLayer()
        if kind == .audio { styleAsAudio() }
        syncLayer()
        relayout()
    }

    /// Аудиоклип, отделённый от видео: тот же файл, только звук.
    init(audioFrom link: LinkedAudio, sourceStart: Double, duration: Double, frame: CGRect) {
        url = link.url
        asset = link.asset
        self.frame = frame
        self.sourceStart = sourceStart
        self.duration = duration
        fileDuration = link.rangeEnd
        state = .ready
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

    /// Разрезать клип в момент `t` (секунды внутри клипа). Этот клип становится левым
    /// куском, возвращается новый правый.
    func split(at t: Double) -> CanvasItem? {
        guard state == .ready, t > 0, t < duration else { return nil }
        let rightFrame = CGRect(x: frame.minX + Timeline.width(forSeconds: t), y: frame.minY,
                                width: Timeline.width(forSeconds: duration - t), height: frame.height)
        let right = CanvasItem(pieceOf: self, sourceStart: sourceStart + t,
                               duration: duration - t, frame: rightFrame)
        duration = t
        frame.size.width = Timeline.width(forSeconds: t)
        relayout()
        return right
    }

    /// Вернуть состояние из истории (undo/redo).
    func restore(sourceStart newStart: Double, duration newDuration: Double, frame newFrame: CGRect) {
        sourceStart = newStart
        duration = newDuration
        frame = newFrame
        relayout()
    }

    /// Подрезка за края: новый отрезок файла и новое положение левого края.
    func trim(sourceStart newStart: Double, duration newDuration: Double, minX: CGFloat) {
        // Левый край сдвинулся — момент 0 клипа теперь в другом месте файла, звук следует за ним.
        audio = audio?.shifted(by: newStart - sourceStart)
        sourceStart = newStart
        duration = newDuration
        frame = CGRect(x: minX, y: frame.minY,
                       width: Timeline.width(forSeconds: newDuration), height: frame.height)
        relayout() // сместились времена плиток и волны, даже если ширина та же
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
                // Постер — один маленький кадр; он же заглушка для ещё не загруженных плиток.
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
                audio = LinkedAudio(asset: asset, url: url, zero: 0, rangeStart: 0, rangeEnd: duration)
                // Звук — отдельный блок под картинкой: клип выше на половину, картинка остаётся прежней.
                if frame.height == Timeline.defaultClipHeight {
                    frame.size.height = Timeline.defaultClipHeight * 1.5
                }
            }

            // Ширина = длительность: одна точка сетки на секунду. Левый край остаётся на месте.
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
            audio = LinkedAudio(asset: asset, url: url, zero: 0, rangeStart: 0, rangeEnd: duration)
            state = .ready
            // Ширина = длительность, как у видео.
            frame.size.width = Timeline.width(forSeconds: max(duration, 0.1))
            relayout()
        } catch {
            state = .failed
            layer.backgroundColor = NSColor(calibratedRed: 0.35, green: 0.12, blue: 0.12, alpha: 1).cgColor
        }
    }

    // MARK: - Filmstrip

    /// Высота полосы звука внизу клипа: у видео со звуком — треть клипа (звук вдвое ниже картинки,
    /// как у отделённого аудиоклипа), у аудиоклипа — весь клип.
    var audioStripHeight: CGFloat {
        if isAudio { return frame.height }
        return audibleRange == nil ? 0 : (frame.height / 3).rounded()
    }

    /// Высота части клипа под ленту кадров.
    private var videoHeight: CGFloat { max(frame.height - audioStripHeight, 1) }

    private var tileWidth: CGFloat {
        max(videoHeight * aspect, frame.width / CGFloat(Self.maxTiles), 1)
    }

    /// Перестроить ленту кадров и полосу звука (после изменения размеров, подрезки, разреза, undo).
    func relayout() {
        layoutFilmstrip()
        layoutAudio()
    }

    /// Полоса звука: тёмный фон по всей ширине и волна там, где звук есть.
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
            videoBackground.zPosition = -1 // под плитками ленты кадров
            audioBackground.zPosition = 1  // поверх плиток
            waveLayer.zPosition = 2
            videoBackground.backgroundColor = Self.videoColor
            audioBackground.backgroundColor = NSColor(calibratedRed: 0.07, green: 0.16, blue: 0.12, alpha: 1).cgColor
            waveLayer.fillColor = NSColor(calibratedRed: 0.42, green: 0.86, blue: 0.58, alpha: 0.9).cgColor
            layer.addSublayer(videoBackground)
            layer.addSublayer(audioBackground)
            layer.addSublayer(waveLayer)
        }
        // У видео со звуком сам клип прозрачный: видео и звук — две части с щелью между ними,
        // а скругление клипа даёт им 4 общих угла (отделённые клипы — у каждого свои 4).
        if kind == .video { layer.backgroundColor = NSColor.clear.cgColor }
        waveLayer.isHidden = false
        positionAudioStrip()

        let strip = audioStripHeight
        if let peaks = WaveformCache.shared.peaks(for: link.url) {
            let inset = isAudio ? 2 : strip * Self.gapShare + 1 // волна не заходит в щель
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
    /// Щель между видео и звуком — не больше этой доли полосы звука.
    private static let gapShare: CGFloat = 0.12
    /// Щель в мировых единицах; канвас задаёт её так, чтобы на экране было ~2 точки.
    private var audioGap: CGFloat = 2

    /// Толщина разделителя между кадрами ленты в мировых единицах.
    private var hairline: CGFloat = 0.5

    /// Слой клипа лежит в мире и масштабируется зумом — разделители кадров пересчитываем,
    /// чтобы на экране их толщина не менялась.
    func setScreenScale(_ scale: CGFloat) {
        let newHairline = 0.5 / scale
        guard abs(newHairline - hairline) > 0.00001 else { return }
        hairline = newHairline
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for tile in tiles { tile.borderWidth = newHairline }
        CATransaction.commit()
    }

    func setAudioGap(_ gap: CGFloat) {
        guard abs(gap - audioGap) > 0.001 else { return }
        audioGap = gap
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        positionAudioStrip()
        CATransaction.commit()
    }

    /// Только рамки слоёв (дёшево — вызывается при каждом зуме).
    private func positionAudioStrip() {
        guard audioBackground.superlayer != nil, state == .ready, audibleRange != nil else { return }
        let strip = audioStripHeight
        let videoBottom = frame.height - strip
        let gap = isAudio ? 0 : min(audioGap, strip * Self.gapShare)
        audioBackground.isHidden = isAudio // у аудиоклипа фоном служит сам клип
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
            // тонкий разделитель между кадрами (толщина постоянная на экране, см. setScreenScale)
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

    /// Точная миниатюра или, пока она грузится, ближайшая более ранняя / постер.
    private func image(forKey key: Int64) -> CGImage? {
        if let exact = thumbs[key] { return exact }
        let earlier = thumbs.keys.filter { $0 <= key }.max()
        return earlier.flatMap { thumbs[$0] } ?? poster
    }

    /// Загрузить миниатюры плиток, попадающих в `visible` (мировые координаты),
    /// ближние к центру — первыми. Плитки вне экрана не декодируются.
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

    private func drainFilmstrip() async {
        while !pending.isEmpty {
            let key = pending.removeFirst()
            guard thumbs[key] == nil else { continue }
            let time = CMTime(value: key, timescale: 1000)
            if let (image, _) = try? await stripGenerator.image(at: time) {
                store(image, for: key)
            }
        }
        worker = nil
    }

    private func store(_ thumb: CGImage, for key: Int64) {
        thumbs[key] = thumb
        thumbOrder.append(key)
        // Вытесняем самые старые невидимые миниатюры.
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

    private func syncLayer() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.frame = visualFrame
        CATransaction.commit()
    }
}

/// Шкала времени канваса: точки сетки стоят через `secondWidth` мировых единиц,
/// и расстояние между соседними точками — ровно одна секунда видео.
enum Timeline {
    static let secondWidth: CGFloat = 16
    /// Высота нового клипа (в точках сетки × secondWidth). Её можно менять за верх/низ клипа.
    static let defaultClipHeight: CGFloat = secondWidth * 6
    static let minClipHeight: CGFloat = secondWidth

    static func width(forSeconds s: Double) -> CGFloat { CGFloat(s) * secondWidth }
    static func seconds(forWidth w: CGFloat) -> Double { Double(w / secondWidth) }

    /// Привязка к ближайшей точке сетки.
    static func snap(_ v: CGFloat) -> CGFloat { (v / secondWidth).rounded() * secondWidth }
    static func snap(_ p: CGPoint) -> CGPoint { CGPoint(x: snap(p.x), y: snap(p.y)) }

    /// Привязка к границе кадра при частоте `fps`.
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
