import AppKit
import AVFoundation

/// Подробная информация о файле клипа. Загружается по запросу (при открытии «Информация»),
/// чтобы не замедлять импорт.
struct ClipInfo {
    var rows: [(String, String)] = []
}

extension CanvasItem {
    func loadInfo() async -> ClipInfo {
        var info = ClipInfo()
        let rate = ProjectSettings.shared.frameRate
        info.rows.append(("Имя", name))
        info.rows.append(("Длительность", "\(rate.timecode(duration))  (\(String(format: "%.2f", duration)) с)"))

        if let track = try? await asset.loadTracks(withMediaType: .video).first {
            if let (natural, transform, fps, formats) = try? await track.load(
                .naturalSize, .preferredTransform, .nominalFrameRate, .formatDescriptions) {
                let r = CGRect(origin: .zero, size: natural).applying(transform)
                info.rows.append(("Разрешение", "\(Int(abs(r.width))) × \(Int(abs(r.height)))"))
                info.rows.append(("Частота кадров", fps > 0 ? String(format: "%.3g fps", fps) : "—"))
                if let desc = formats.first {
                    info.rows.append(("Кодек", Self.codecName(CMFormatDescriptionGetMediaSubType(desc))))
                }
            }
            if let bitrate = try? await track.load(.estimatedDataRate), bitrate > 0 {
                info.rows.append(("Битрейт видео", String(format: "%.1f Мбит/с", bitrate / 1_000_000)))
            }
        }

        let audio = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        info.rows.append(("Звук", audio.isEmpty ? "нет" : "\(audio.count) дорожк\(audio.count == 1 ? "а" : "и")"))

        let dateFormatter = DateFormatter()
        dateFormatter.dateStyle = .medium
        dateFormatter.timeStyle = .medium

        // Дата съёмки из метаданных контейнера (если камера её записала).
        if let item = try? await asset.load(.creationDate),
           let date = try? await item.load(.dateValue) {
            info.rows.append(("Дата съёмки", dateFormatter.string(from: date)))
        }

        let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey, .fileSizeKey])
        if let created = values?.creationDate {
            info.rows.append(("Файл создан", dateFormatter.string(from: created)))
        }
        if let modified = values?.contentModificationDate {
            info.rows.append(("Файл изменён", dateFormatter.string(from: modified)))
        }
        if let size = values?.fileSize {
            info.rows.append(("Размер", ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)))
        }
        info.rows.append(("Путь", url.deletingLastPathComponent().path))
        return info
    }

    private static func codecName(_ code: FourCharCode) -> String {
        switch code {
        case kCMVideoCodecType_H264: return "H.264"
        case kCMVideoCodecType_HEVC: return "HEVC (H.265)"
        case kCMVideoCodecType_AppleProRes422: return "ProRes 422"
        case kCMVideoCodecType_AppleProRes422HQ: return "ProRes 422 HQ"
        case kCMVideoCodecType_AppleProRes422LT: return "ProRes 422 LT"
        case kCMVideoCodecType_AppleProRes422Proxy: return "ProRes 422 Proxy"
        case kCMVideoCodecType_AppleProRes4444: return "ProRes 4444"
        case kCMVideoCodecType_JPEG, kCMVideoCodecType_JPEG_OpenDML: return "Motion JPEG"
        default:
            let chars = [24, 16, 8, 0].map { Character(UnicodeScalar(UInt8((code >> $0) & 0xFF))) }
            return String(chars).trimmingCharacters(in: .whitespaces)
        }
    }
}

/// Поповер «Информация о клипе».
@MainActor
final class ClipInfoViewController: NSViewController {
    private let item: CanvasItem
    private let grid = NSGridView()
    private let spinner = NSProgressIndicator()

    init(item: CanvasItem) {
        self.item = item
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let title = NSTextField(labelWithString: "Информация о клипе")
        title.font = .systemFont(ofSize: 13, weight: .semibold)

        grid.rowSpacing = 6
        grid.columnSpacing = 14

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)

        let stack = NSStackView(views: [title, spinner, grid])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 16, right: 16)
        view = stack

        Task { [weak self] in
            guard let self else { return }
            let info = await item.loadInfo()
            show(info)
        }
    }

    private func show(_ info: ClipInfo) {
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        for (key, value) in info.rows {
            let k = NSTextField(labelWithString: key)
            k.textColor = .secondaryLabelColor
            k.alignment = .right
            let v = NSTextField(labelWithString: value)
            v.isSelectable = true
            v.lineBreakMode = .byTruncatingMiddle
            v.preferredMaxLayoutWidth = 320
            v.widthAnchor.constraint(lessThanOrEqualToConstant: 320).isActive = true
            grid.addRow(with: [k, v])
        }
        grid.column(at: 0).xPlacement = .trailing
    }
}
