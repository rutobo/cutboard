import AppKit

/// Content of the canvas settings popover (opened via the gear button in the window titlebar).
@MainActor
final class SettingsViewController: NSViewController {
    private let fpsPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let hideNamesCheckbox = NSButton(checkboxWithTitle: "Hide clip names", target: nil, action: nil)
    private let showSubtitlesCheckbox = NSButton(checkboxWithTitle: "Show subtitles on video", target: nil, action: nil)

    // Speech recognition section
    private let enginePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let whisperPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let whisperLanguagePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let whisperActionButton = NSButton(title: "Download", target: nil, action: nil)
    private let whisperStatusLabel = NSTextField(labelWithString: "")
    private let whisperProgress = NSProgressIndicator()

    override func loadView() {
        let title = NSTextField(labelWithString: "Canvas Settings")
        title.font = .systemFont(ofSize: 13, weight: .semibold)

        let fpsLabel = NSTextField(labelWithString: "Frame Rate")
        fpsPopup.addItems(withTitles: FrameRate.all.map { "\($0.title) fps" })
        fpsPopup.target = self
        fpsPopup.action = #selector(fpsChanged)

        let row = NSStackView(views: [fpsLabel, fpsPopup])
        row.orientation = .horizontal
        row.spacing = 12

        hideNamesCheckbox.target = self
        hideNamesCheckbox.action = #selector(hideNamesChanged)

        showSubtitlesCheckbox.target = self
        showSubtitlesCheckbox.action = #selector(showSubtitlesChanged)

        // Separator + Speech recognition section
        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false

        let whisperTitle = NSTextField(labelWithString: "Speech Recognition")
        whisperTitle.font = .systemFont(ofSize: 13, weight: .semibold)

        let engineLabel = NSTextField(labelWithString: "Engine")
        enginePopup.addItems(withTitles: SpeechEngine.allCases.map(\.title))
        enginePopup.target = self
        enginePopup.action = #selector(engineChanged)

        let engineRow = NSStackView(views: [engineLabel, enginePopup])
        engineRow.orientation = .horizontal
        engineRow.spacing = 12

        whisperPopup.target = self
        whisperPopup.action = #selector(whisperModelChanged)
        whisperPopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 230).isActive = true

        whisperActionButton.bezelStyle = .rounded
        whisperActionButton.target = self
        whisperActionButton.action = #selector(whisperActionClicked)

        let whisperRow = NSStackView(views: [whisperPopup, whisperActionButton])
        whisperRow.orientation = .horizontal
        whisperRow.spacing = 8

        let langLabel = NSTextField(labelWithString: "Default Language")
        whisperLanguagePopup.addItems(withTitles: WhisperLanguage.all.map(\.title))
        whisperLanguagePopup.target = self
        whisperLanguagePopup.action = #selector(whisperLanguageChanged)

        let langRow = NSStackView(views: [langLabel, whisperLanguagePopup])
        langRow.orientation = .horizontal
        langRow.spacing = 12

        whisperStatusLabel.font = .systemFont(ofSize: 11)
        whisperStatusLabel.textColor = .secondaryLabelColor
        whisperStatusLabel.lineBreakMode = .byWordWrapping
        whisperStatusLabel.preferredMaxLayoutWidth = 310

        whisperProgress.style = .bar
        whisperProgress.isIndeterminate = false
        whisperProgress.minValue = 0
        whisperProgress.maxValue = 1
        whisperProgress.isHidden = true
        whisperProgress.translatesAutoresizingMaskIntoConstraints = false
        whisperProgress.widthAnchor.constraint(equalToConstant: 310).isActive = true

        let stack = NSStackView(views: [
            title, row, hideNamesCheckbox, showSubtitlesCheckbox,
            separator,
            whisperTitle, engineRow, whisperRow, langRow, whisperProgress, whisperStatusLabel,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 16, right: 16)
        separator.widthAnchor.constraint(equalToConstant: 310).isActive = true
        view = stack

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(whisperStateChanged),
            name: .whisperModelsDidChange,
            object: nil
        )
        syncSelection()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        syncSelection()
    }

    @objc private func whisperStateChanged() {
        syncWhisperUI()
    }

    private func syncSelection() {
        let current = ProjectSettings.shared.frameRate
        fpsPopup.selectItem(at: FrameRate.all.firstIndex(of: current) ?? 0)
        hideNamesCheckbox.state = ProjectSettings.shared.hideClipNames ? .on : .off
        showSubtitlesCheckbox.state = ProjectSettings.shared.showSubtitles ? .on : .off
        syncWhisperUI()
    }

    private func syncWhisperUI() {
        let mgr = WhisperModelManager.shared
        let selected = mgr.selectedSpec
        let engineModels = WhisperModelSpec.models(for: mgr.selectedEngine)

        if let engineIdx = SpeechEngine.allCases.firstIndex(of: mgr.selectedEngine) {
            enginePopup.selectItem(at: engineIdx)
        }

        whisperPopup.removeAllItems()
        for spec in engineModels {
            let mark = mgr.isDownloaded(spec.id) ? "✓ " : ""
            whisperPopup.addItem(withTitle: "\(mark)\(spec.title) (\(spec.sizeLabel))")
        }
        if let idx = engineModels.firstIndex(of: selected) {
            whisperPopup.selectItem(at: idx)
        } else if !engineModels.isEmpty {
            whisperPopup.selectItem(at: 0)
        }
        if let langIdx = WhisperLanguage.all.firstIndex(of: mgr.selectedLanguage) {
            whisperLanguagePopup.selectItem(at: langIdx)
        }

        let isBusy = mgr.downloadingModelID != nil
        enginePopup.isEnabled = !isBusy
        whisperPopup.isEnabled = !isBusy

        if let activeDownload = mgr.downloadingModelID {
            let pct = Int((mgr.downloadProgress * 100).rounded())
            whisperProgress.isHidden = false
            whisperProgress.doubleValue = mgr.downloadProgress
            whisperActionButton.title = "Downloading…"
            whisperActionButton.isEnabled = false
            let name = WhisperModelSpec.all.first(where: { $0.id == activeDownload })?.title ?? activeDownload
            whisperStatusLabel.stringValue = "Downloading \(name): \(pct)% (stored in Application Support)"
        } else if mgr.isDownloaded(selected.id) {
            whisperProgress.isHidden = true
            whisperActionButton.title = "Delete"
            whisperActionButton.isEnabled = true
            whisperStatusLabel.stringValue = "Downloaded · \(selected.note)"
        } else {
            whisperProgress.isHidden = true
            whisperActionButton.title = "Download"
            whisperActionButton.isEnabled = true
            if let err = mgr.lastError {
                whisperStatusLabel.stringValue = "Error: \(err)"
            } else {
                whisperStatusLabel.stringValue = "Not downloaded · \(selected.note)"
            }
        }
    }

    @objc private func hideNamesChanged() {
        ProjectSettings.shared.hideClipNames = hideNamesCheckbox.state == .on
    }

    @objc private func showSubtitlesChanged() {
        ProjectSettings.shared.showSubtitles = showSubtitlesCheckbox.state == .on
    }

    @objc private func fpsChanged() {
        let i = fpsPopup.indexOfSelectedItem
        guard FrameRate.all.indices.contains(i) else { return }
        ProjectSettings.shared.frameRate = FrameRate.all[i]
    }

    @objc private func engineChanged() {
        let i = enginePopup.indexOfSelectedItem
        guard SpeechEngine.allCases.indices.contains(i) else { return }
        WhisperModelManager.shared.selectedEngine = SpeechEngine.allCases[i]
        syncWhisperUI()
    }

    @objc private func whisperModelChanged() {
        let specs = WhisperModelSpec.models(for: WhisperModelManager.shared.selectedEngine)
        let i = whisperPopup.indexOfSelectedItem
        guard specs.indices.contains(i) else { return }
        WhisperModelManager.shared.selectedModelID = specs[i].id
    }

    @objc private func whisperLanguageChanged() {
        let i = whisperLanguagePopup.indexOfSelectedItem
        guard WhisperLanguage.all.indices.contains(i) else { return }
        WhisperModelManager.shared.selectedLanguageCode = WhisperLanguage.all[i].code
    }

    @objc private func whisperActionClicked() {
        let mgr = WhisperModelManager.shared
        let spec = mgr.selectedSpec
        if mgr.isDownloaded(spec.id) {
            try? mgr.deleteModel(spec.id)
            syncWhisperUI()
        } else {
            Task { @MainActor in
                _ = try? await mgr.download(modelID: spec.id)
                self.syncWhisperUI()
            }
        }
    }
}

/// Gear button on the trailing side of the window titlebar.
@MainActor
final class SettingsAccessory: NSTitlebarAccessoryViewController {
    private let popover = NSPopover()
    private let button: NSButton

    override init(nibName: NSNib.Name?, bundle: Bundle?) {
        let image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "Settings")!
        button = NSButton(image: image, target: nil, action: nil)
        super.init(nibName: nibName, bundle: bundle)

        button.isBordered = false
        button.imagePosition = .imageOnly
        button.symbolConfiguration = .init(pointSize: 14, weight: .regular)
        button.contentTintColor = .secondaryLabelColor
        button.toolTip = "Canvas Settings (⌘,)"
        button.target = self
        button.action = #selector(toggle(_:))

        popover.behavior = .transient
        popover.contentViewController = SettingsViewController()

        let transcriptImage = NSImage(systemSymbolName: "text.quote", accessibilityDescription: "Timeline Transcript")!
        let transcriptButton = NSButton(image: transcriptImage, target: nil, action: #selector(CanvasView.toggleTranscriptPanel(_:)))
        transcriptButton.isBordered = false
        transcriptButton.imagePosition = .imageOnly
        transcriptButton.symbolConfiguration = .init(pointSize: 14, weight: .regular)
        transcriptButton.contentTintColor = .secondaryLabelColor
        transcriptButton.toolTip = "Timeline Transcript (⇧⌘T)"

        let previewImage = NSImage(systemSymbolName: "pip", accessibilityDescription: "Floating Preview")!
        let previewButton = NSButton(image: previewImage, target: nil, action: #selector(CanvasView.togglePreview(_:)))
        previewButton.isBordered = false
        previewButton.imagePosition = .imageOnly
        previewButton.symbolConfiguration = .init(pointSize: 14, weight: .regular)
        previewButton.contentTintColor = .secondaryLabelColor
        previewButton.toolTip = "Floating Preview (P)"

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 96, height: 28))
        transcriptButton.frame = NSRect(x: 6, y: 2, width: 24, height: 24)
        previewButton.frame = NSRect(x: 34, y: 2, width: 24, height: 24)
        button.frame = NSRect(x: 62, y: 2, width: 24, height: 24)
        container.addSubview(transcriptButton)
        container.addSubview(previewButton)
        container.addSubview(button)
        view = container
        layoutAttribute = .trailing
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc func toggle(_ sender: Any?) {
        if popover.isShown {
            popover.performClose(sender)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }
}
