import AppKit

/// OpenRouter's catalog is too large for a single scrolling menu. Search the
/// full catalog by display name or exact provider/model ID without truncation.
@MainActor
final class OpenRouterModelPicker: NSObject, NSSearchFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    struct Item: Equatable {
        let id: String
        let name: String

        func matches(_ query: String) -> Bool {
            let searchable = name + " " + id
            return query.split(whereSeparator: \.isWhitespace).allSatisfy {
                searchable.range(of: String($0), options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
        }
    }

    let panel = CommandBarPanel(contentRect: NSRect(x: 0, y: 0, width: 620, height: 480),
                                styleMask: [.titled], backing: .buffered, defer: false)
    let field = NSSearchField()
    let table = CommandBarTable()
    private let count = NSTextField(labelWithString: "")
    private let empty = NSTextField(wrappingLabelWithString: "")
    private let choose = ThemedButton(title: "Use Model", target: nil, action: nil)
    private var items: [Item] = []
    private(set) var results: [Item] = []
    private var selected = ""
    private var isLoading = false
    private var onSelect: ((String) -> Void)?
    private var presentationID: UUID?
    private weak var owner: NSWindow?
    private weak var previousResponder: NSResponder?
    var isVisible: Bool { panel.sheetParent != nil }

    override init() {
        super.init()
        panel.title = "OpenRouter Models"
        panel.appearance = InterfaceStyle.current.appearance
        panel.isReleasedWhenClosed = false
        panel.isMovable = false
        panel.setAccessibilityLabel("Choose an OpenRouter model")
        let surface = WorkspaceSurface()
        panel.contentView = surface
        let heading = NSTextField(labelWithString: "Choose an OpenRouter model")
        heading.font = .systemFont(ofSize: 18, weight: .semibold)
        field.placeholderString = "Search by model name or provider/model ID"
        field.font = .systemFont(ofSize: 14)
        field.sendsSearchStringImmediately = true
        field.sendsWholeSearchString = false
        field.delegate = self
        field.setAccessibilityLabel("Search OpenRouter models")
        table.addTableColumn(NSTableColumn(identifier: .init("openRouterModel")))
        table.headerView = nil
        table.rowHeight = 50
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.style = .plain
        table.delegate = self
        table.dataSource = self
        table.target = self
        table.doubleAction = #selector(activateSelection)
        table.onActivate = { [weak self] in self?.activateSelection() }
        table.onCancel = { [weak self] in self?.dismiss() }
        table.setAccessibilityLabel("OpenRouter model search results")
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .lineBorder
        empty.textColor = .secondaryLabelColor
        empty.font = .systemFont(ofSize: 13)
        empty.alignment = .center
        count.font = .systemFont(ofSize: 11)
        count.textColor = .secondaryLabelColor
        let cancel = ThemedButton(title: "Cancel", target: self, action: #selector(cancelSelection))
        cancel.bezelStyle = .rounded
        cancel.font = Typography.interface
        cancel.keyEquivalent = "\u{1b}"
        choose.target = self
        choose.action = #selector(activateSelection)
        choose.bezelStyle = .rounded
        choose.font = Typography.interface
        choose.keyEquivalent = "\r"
        for view in [heading, field, scroll, empty, count, cancel, choose] {
            view.translatesAutoresizingMaskIntoConstraints = false
            surface.addSubview(view)
        }
        NSLayoutConstraint.activate([
            heading.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 22),
            heading.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -22),
            heading.topAnchor.constraint(equalTo: surface.topAnchor, constant: 20),
            field.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            field.trailingAnchor.constraint(equalTo: heading.trailingAnchor),
            field.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 16),
            field.heightAnchor.constraint(equalToConstant: 28),
            scroll.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: heading.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 12),
            scroll.bottomAnchor.constraint(equalTo: count.topAnchor, constant: -10),
            empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            empty.widthAnchor.constraint(lessThanOrEqualTo: scroll.widthAnchor, constant: -36),
            count.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            count.trailingAnchor.constraint(equalTo: heading.trailingAnchor),
            count.bottomAnchor.constraint(equalTo: choose.topAnchor, constant: -16),
            choose.trailingAnchor.constraint(equalTo: heading.trailingAnchor),
            choose.bottomAnchor.constraint(equalTo: surface.bottomAnchor, constant: -18),
            cancel.trailingAnchor.constraint(equalTo: choose.leadingAnchor, constant: -8),
            cancel.centerYAnchor.constraint(equalTo: choose.centerYAnchor)
        ])
    }

    static func catalogItems(_ records: [[String: Any]]) -> [Item] {
        var seen = Set<String>()
        return records.compactMap { record -> Item? in
            guard let id = ModelCatalog.identifier(record), seen.insert(id).inserted else { return nil }
            let name = (record["displayName"] as? String ?? record["name"] as? String ?? id)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return Item(id: id, name: name.isEmpty ? id : name)
        }.sorted {
            let comparison = $0.name.localizedStandardCompare($1.name)
            return comparison == .orderedSame ? $0.id < $1.id : comparison == .orderedAscending
        }
    }

    func show(in window: NSWindow, records: [[String: Any]], selected: String, isLoading: Bool = false,
              onSelect: @escaping (String) -> Void) {
        guard !isVisible, window.attachedSheet == nil else { return }
        panel.appearance = window.appearance ?? InterfaceStyle.current.appearance
        owner = window
        previousResponder = window.firstResponder
        items = Self.catalogItems(records)
        self.selected = selected
        self.isLoading = isLoading
        self.onSelect = onSelect
        let presentationID = UUID()
        self.presentationID = presentationID
        field.stringValue = ""
        updateResults()
        window.beginSheet(panel) { [weak self] _ in
            guard self?.presentationID == presentationID else { return }
            self?.clear()
        }
        panel.makeFirstResponder(field)
    }

    /// Discovery can finish while the sheet is open. Keep the user's search
    /// and highlighted result while replacing the catalog underneath it.
    func update(records: [[String: Any]], selected: String, isLoading: Bool = false) {
        let highlighted = results.indices.contains(table.selectedRow) ? results[table.selectedRow].id : nil
        items = Self.catalogItems(records)
        self.selected = selected
        self.isLoading = isLoading
        updateResults(preserving: highlighted)
    }

    func dismiss() {
        guard let owner = panel.sheetParent ?? owner else { clear(); return }
        let previousResponder = previousResponder
        owner.endSheet(panel)
        panel.orderOut(nil)
        if let previousResponder { owner.makeFirstResponder(previousResponder) }
        clear()
    }

    private func clear() {
        onSelect = nil
        presentationID = nil
        items = []
        results = []
        owner = nil
        previousResponder = nil
    }

    @objc private func cancelSelection() { dismiss() }
    func controlTextDidChange(_ obj: Notification) { updateResults() }

    func updateResults(preserving highlightedID: String? = nil) {
        let query = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        results = items.filter { $0.matches(query) }
        table.reloadData()
        empty.isHidden = !results.isEmpty
        empty.stringValue = items.isEmpty
            ? (isLoading ? "Loading OpenRouter models…" : "No models loaded. Close this picker and choose Refresh Models. Connect your account in Settings → Accounts → OpenRouter if needed.")
            : "No matching models. Try a model name or provider."
        count.stringValue = query.isEmpty ? "\(items.count) models" : "\(results.count) of \(items.count) models"
        if isLoading { count.stringValue += " · refreshing…" }
        choose.isEnabled = !results.isEmpty
        guard !results.isEmpty else { return }
        let row = highlightedID.flatMap { id in results.firstIndex(where: { $0.id == id }) }
            ?? (query.isEmpty ? results.firstIndex(where: { $0.id == selected }) ?? 0 : 0)
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    func moveSelection(by offset: Int) {
        guard !results.isEmpty else { return }
        let row = (max(0, table.selectedRow) + offset + results.count) % results.count
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    @objc func activateSelection() {
        guard results.indices.contains(table.selectedRow) else { return }
        let id = results[table.selectedRow].id
        let callback = onSelect
        dismiss()
        callback?(id)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)): moveSelection(by: 1)
        case #selector(NSResponder.moveUp(_:)): moveSelection(by: -1)
        case #selector(NSResponder.insertNewline(_:)): activateSelection()
        case #selector(NSResponder.cancelOperation(_:)): dismiss()
        default: return false
        }
        return true
    }

    func numberOfRows(in tableView: NSTableView) -> Int { results.count }
    func tableViewSelectionDidChange(_ notification: Notification) {
        choose.isEnabled = results.indices.contains(table.selectedRow)
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard results.indices.contains(row) else { return nil }
        let item = results[row]
        let identifier = NSUserInterfaceItemIdentifier("openRouterModelCell")
        let cell = (tableView.makeView(withIdentifier: identifier, owner: self) as? OpenRouterModelCell) ?? OpenRouterModelCell()
        cell.identifier = identifier
        cell.name.stringValue = item.name
        cell.modelID.stringValue = item.id
        cell.checkmark.isHidden = item.id != selected
        cell.toolTip = item.name + "\n" + item.id
        cell.setAccessibilityLabel(item.name + ", " + item.id + (item.id == selected ? ", current model" : ""))
        return cell
    }
}

@MainActor
private final class OpenRouterModelCell: NSTableCellView {
    let name = NSTextField(labelWithString: "")
    let modelID = NSTextField(labelWithString: "")
    let checkmark = NSImageView(image: NSImage(systemSymbolName: "checkmark", accessibilityDescription: "Current model")!)

    init() {
        super.init(frame: .zero)
        name.font = .systemFont(ofSize: 13, weight: .medium)
        name.lineBreakMode = .byTruncatingTail
        modelID.font = .systemFont(ofSize: 11)
        modelID.textColor = .secondaryLabelColor
        modelID.lineBreakMode = .byTruncatingMiddle
        textField = name
        for view in [name, modelID, checkmark] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            name.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            name.trailingAnchor.constraint(equalTo: checkmark.leadingAnchor, constant: -10),
            name.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            modelID.leadingAnchor.constraint(equalTo: name.leadingAnchor),
            modelID.trailingAnchor.constraint(equalTo: name.trailingAnchor),
            modelID.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 3),
            checkmark.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            checkmark.widthAnchor.constraint(equalToConstant: 14),
            checkmark.heightAnchor.constraint(equalToConstant: 14),
            checkmark.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError("Not implemented") }
}
