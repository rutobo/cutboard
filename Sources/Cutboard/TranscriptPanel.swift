import AppKit

/// A single transcript line mapped to a clip and timeline position.
struct TranscriptPanelEntry: Equatable {
    let id: String
    let clipID: UUID
    let clipName: String
    let layer: Int
    let timelineStart: Double
    let timelineEnd: Double
    let sourceStart: Double
    let sourceEnd: Double
    let text: String
    let markerLabels: [String]
}

/// All transcript entries belonging to a single Timeline block.
struct TranscriptPanelTimeline: Equatable {
    let id: UUID
    let name: String
    let duration: Double
    let entries: [TranscriptPanelEntry]
}

/// Floating native dark panel displaying chronological transcripts for a Timeline block.
@MainActor
final class TranscriptPanel: NSPanel, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    var onSelectEntry: ((TranscriptPanelEntry) -> Void)?

    private var timelines: [TranscriptPanelTimeline] = []
    private var selectedTimelineID: UUID?
    private var activeClipID: UUID?
    private var filteredEntries: [TranscriptPanelEntry] = []
    private var isUpdatingProgrammatically = false

    private let timelinePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let copyButton = NSButton(title: "Copy", target: nil, action: nil)
    private let searchField = NSSearchField(frame: .zero)
    private let scrollView = NSScrollView(frame: .zero)
    private let tableView = NSTableView(frame: .zero)
    private let emptyLabel = NSTextField(wrappingLabelWithString: "")

    private static let cellIdentifier = NSUserInterfaceItemIdentifier("TranscriptCell")
    private static let columnIdentifier = NSUserInterfaceItemIdentifier("TranscriptColumn")

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 500),
            styleMask: [.titled, .closable, .resizable, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        title = "Timeline Transcript"
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        appearance = NSAppearance(named: .darkAqua)
        backgroundColor = NSColor(calibratedWhite: 0.12, alpha: 1)
        minSize = NSSize(width: 280, height: 240)

        setupUI()

        if !setFrameUsingName("CutboardTranscript") {
            center()
        }
        setFrameAutosaveName("CutboardTranscript")
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    private func setupUI() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 500))
        container.translatesAutoresizingMaskIntoConstraints = false

        timelinePopup.translatesAutoresizingMaskIntoConstraints = false
        timelinePopup.controlSize = .regular
        timelinePopup.target = self
        timelinePopup.action = #selector(timelineSelectionChanged(_:))
        timelinePopup.setContentHuggingPriority(.defaultLow, for: .horizontal)
        timelinePopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        copyButton.translatesAutoresizingMaskIntoConstraints = false
        copyButton.bezelStyle = .rounded
        copyButton.target = self
        copyButton.action = #selector(copyScript(_:))
        copyButton.toolTip = "Copy filtered transcript to clipboard"
        copyButton.setContentHuggingPriority(.required, for: .horizontal)

        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.placeholderString = "Filter transcript…"
        searchField.delegate = self

        let column = NSTableColumn(identifier: Self.columnIdentifier)
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.usesAutomaticRowHeights = true
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .regular
        tableView.intercellSpacing = NSSize(width: 0, height: 4)
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(tableViewClicked(_:))

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.alignment = .center
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.font = .systemFont(ofSize: 12.5, weight: .regular)
        emptyLabel.isEditable = false
        emptyLabel.isSelectable = false
        emptyLabel.maximumNumberOfLines = 0

        container.addSubview(timelinePopup)
        container.addSubview(copyButton)
        container.addSubview(searchField)
        container.addSubview(scrollView)
        container.addSubview(emptyLabel)

        NSLayoutConstraint.activate([
            timelinePopup.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
            timelinePopup.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            timelinePopup.trailingAnchor.constraint(equalTo: copyButton.leadingAnchor, constant: -8),

            copyButton.centerYAnchor.constraint(equalTo: timelinePopup.centerYAnchor),
            copyButton.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),

            searchField.topAnchor.constraint(equalTo: timelinePopup.bottomAnchor, constant: 8),
            searchField.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            searchField.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),

            scrollView.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 8),
            scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: container.bottomAnchor),

            emptyLabel.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
            emptyLabel.leadingAnchor.constraint(greaterThanOrEqualTo: scrollView.leadingAnchor, constant: 24),
            emptyLabel.trailingAnchor.constraint(lessThanOrEqualTo: scrollView.trailingAnchor, constant: -24),
        ])

        contentView = container
        applyFilterAndReload()
    }

    func update(
        timelines: [TranscriptPanelTimeline],
        selectedTimelineID: UUID? = nil,
        activeClipID: UUID? = nil
    ) {
        if timelines == self.timelines && selectedTimelineID == nil && activeClipID == self.activeClipID {
            return
        }
        if let explicitID = selectedTimelineID,
           timelines == self.timelines && explicitID == self.selectedTimelineID && activeClipID == self.activeClipID {
            return
        }

        self.timelines = timelines
        self.activeClipID = activeClipID

        if let explicit = selectedTimelineID, timelines.contains(where: { $0.id == explicit }) {
            self.selectedTimelineID = explicit
        } else if let current = self.selectedTimelineID, timelines.contains(where: { $0.id == current }) {
            // Preserve user's chosen timeline.
        } else {
            self.selectedTimelineID = timelines.first?.id
        }

        rebuildTimelinePopup()
        applyFilterAndReload()
    }

    private func rebuildTimelinePopup() {
        isUpdatingProgrammatically = true
        defer { isUpdatingProgrammatically = false }

        timelinePopup.removeAllItems()
        if timelines.isEmpty {
            timelinePopup.addItem(withTitle: "No Timelines")
            timelinePopup.isEnabled = false
            return
        }

        timelinePopup.isEnabled = true
        var selectedIndex = 0
        for (idx, tl) in timelines.enumerated() {
            let title = "\(tl.name)  (\(Self.formatTimestamp(tl.duration)))"
            timelinePopup.addItem(withTitle: title)
            timelinePopup.lastItem?.representedObject = tl.id
            if tl.id == selectedTimelineID {
                selectedIndex = idx
            }
        }
        timelinePopup.selectItem(at: selectedIndex)
    }

    private func applyFilterAndReload() {
        isUpdatingProgrammatically = true
        defer { isUpdatingProgrammatically = false }

        let previouslySelectedRow = tableView.selectedRow
        let previouslySelectedID = (previouslySelectedRow >= 0 && previouslySelectedRow < filteredEntries.count)
            ? filteredEntries[previouslySelectedRow].id
            : nil

        let allEntries = timelines.first(where: { $0.id == selectedTimelineID })?.entries ?? []
        let query = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)

        if query.isEmpty {
            filteredEntries = allEntries
        } else {
            filteredEntries = allEntries.filter { entry in
                entry.text.localizedCaseInsensitiveContains(query)
                    || entry.clipName.localizedCaseInsensitiveContains(query)
                    || entry.markerLabels.contains { $0.localizedCaseInsensitiveContains(query) }
            }
        }

        tableView.reloadData()
        if let prevID = previouslySelectedID,
           let newRow = filteredEntries.firstIndex(where: { $0.id == prevID }) {
            tableView.selectRowIndexes(IndexSet(integer: newRow), byExtendingSelection: false)
        }
        copyButton.isEnabled = !filteredEntries.isEmpty

        if filteredEntries.isEmpty {
            emptyLabel.isHidden = false
            if !query.isEmpty {
                emptyLabel.stringValue = "No matches for \"\(query)\"."
            } else {
                emptyLabel.stringValue = "No transcripts on this timeline yet.\nRight-click a clip → Transcribe Clip or use MCP transcribe_clip."
            }
        } else {
            emptyLabel.isHidden = true
        }
    }

    // MARK: - Actions

    @objc private func timelineSelectionChanged(_ sender: Any?) {
        guard !isUpdatingProgrammatically else { return }
        selectedTimelineID = timelinePopup.selectedItem?.representedObject as? UUID
        applyFilterAndReload()
    }

    @objc private func copyScript(_ sender: Any?) {
        guard !filteredEntries.isEmpty else { return }
        let formatted = filteredEntries
            .map { "[\(Self.formatTimestamp($0.timelineStart))] \($0.text)" }
            .joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(formatted, forType: .string)
    }

    @objc private func tableViewClicked(_ sender: Any?) {
        let row = tableView.clickedRow
        guard row >= 0, row < filteredEntries.count else { return }
        onSelectEntry?(filteredEntries[row])
    }

    // MARK: - NSSearchFieldDelegate

    func controlTextDidChange(_ obj: Notification) {
        applyFilterAndReload()
    }

    // MARK: - NSTableViewDataSource & NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        filteredEntries.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0, row < filteredEntries.count else { return nil }
        let entry = filteredEntries[row]
        let cell: TranscriptCellView
        if let reused = tableView.makeView(withIdentifier: Self.cellIdentifier, owner: self) as? TranscriptCellView {
            cell = reused
        } else {
            cell = TranscriptCellView()
            cell.identifier = Self.cellIdentifier
        }
        cell.configure(entry: entry, isHighlighted: activeClipID == entry.clipID)
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isUpdatingProgrammatically, tableView.clickedRow < 0 else { return }
        let row = tableView.selectedRow
        guard row >= 0, row < filteredEntries.count else { return }
        onSelectEntry?(filteredEntries[row])
    }

    fileprivate static func formatTimestamp(_ seconds: Double) -> String {
        let clamped = max(0, seconds)
        let totalTenths = Int((clamped * 10).rounded())
        let tenths = totalTenths % 10
        let totalSecs = totalTenths / 10
        let secs = totalSecs % 60
        let mins = (totalSecs / 60) % 60
        let hours = totalSecs / 3600
        if hours > 0 {
            return String(format: "%d:%02d:%02d.%d", hours, mins, secs, tenths)
        }
        return String(format: "%d:%02d.%d", mins, secs, tenths)
    }
}

@MainActor
private final class TranscriptCellView: NSTableCellView {
    private let metaLabel = NSTextField(labelWithString: "")
    private let bodyLabel = NSTextField(wrappingLabelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 6

        metaLabel.translatesAutoresizingMaskIntoConstraints = false
        metaLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        metaLabel.textColor = NSColor(calibratedRed: 0.45, green: 0.85, blue: 0.82, alpha: 0.92)
        metaLabel.lineBreakMode = .byTruncatingTail
        metaLabel.usesSingleLineMode = true

        bodyLabel.translatesAutoresizingMaskIntoConstraints = false
        bodyLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        bodyLabel.textColor = .white
        bodyLabel.usesSingleLineMode = false
        bodyLabel.lineBreakMode = .byWordWrapping
        bodyLabel.maximumNumberOfLines = 0

        addSubview(metaLabel)
        addSubview(bodyLabel)

        NSLayoutConstraint.activate([
            metaLabel.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            metaLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            metaLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),

            bodyLabel.topAnchor.constraint(equalTo: metaLabel.bottomAnchor, constant: 3),
            bodyLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            bodyLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            bodyLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(entry: TranscriptPanelEntry, isHighlighted: Bool) {
        let layerStr = entry.layer == 0 ? "L0" : (entry.layer > 0 ? "L+\(entry.layer)" : "L\(entry.layer)")
        var meta = "\(TranscriptPanel.formatTimestamp(entry.timelineStart))  ·  \(layerStr)  ·  \(entry.clipName)"
        if !entry.markerLabels.isEmpty {
            meta += "  ⚑ \(entry.markerLabels.joined(separator: ", "))"
        }
        metaLabel.stringValue = meta
        bodyLabel.stringValue = entry.text
        layer?.backgroundColor = isHighlighted
            ? NSColor(calibratedRed: 0.16, green: 0.84, blue: 0.78, alpha: 0.16).cgColor
            : NSColor.clear.cgColor
    }
}
