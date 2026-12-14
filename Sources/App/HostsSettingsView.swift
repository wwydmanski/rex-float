import AppKit
import RexModel

/// Settings → Remote Hosts: Rex's host list in the user's order. Drag rows to reorder (the order is
/// Rex Float's own), double-click a name or address to change it, + adds (installing Rex if needed),
/// − takes a host off the list. Changes go to Rex with hosts.put / hosts.remove, so Rex.app sees them too.
@MainActor
final class HostsSettingsView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    var load: () async -> [HostRecord]? = { nil }
    var edit: (String, String, String) async -> String? = { _, _, _ in nil }
    var remove: (String) async -> Bool = { _ in false }
    var add: (String, @escaping @Sendable (AddHostStep) -> Void) -> Void = { _, _ in }
    var install: (String, @escaping @Sendable (AddHostStep) -> Void) -> Void = { _, _ in }
    var orderChanged: ([String]) -> Void = { _ in }
    /// Called after the host list itself changed (added, edited, removed).
    var listChanged: () -> Void = {}

    private var records: [HostRecord] = []
    private let table = NSTableView()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let removeButton = NSButton()
    private let upButton = NSButton()
    private let downButton = NSButton()
    private static let rowType = NSPasteboard.PasteboardType("com.rexfloat.host-row")

    override init(frame: NSRect) {
        super.init(frame: frame)
        let title = NSTextField(labelWithString: "Remote hosts")
        title.font = .boldSystemFont(ofSize: NSFont.systemFontSize)

        for (id, name, width) in [("label", "Name", 150.0), ("endpoint", "Address", 300.0)] {
            let column = NSTableColumn(identifier: .init(id))
            column.title = name
            column.width = width
            table.addTableColumn(column)
        }
        table.dataSource = self
        table.delegate = self
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = false
        table.rowHeight = 22
        table.registerForDraggedTypes([Self.rowType])
        table.draggingDestinationFeedbackStyle = .gap
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder

        let addButton = Self.button("plus", "Add a host (user@host)", self, #selector(addHost))
        Self.configure(removeButton, "minus", "Remove the selected host from the list", self, #selector(removeHost))
        Self.configure(upButton, "chevron.up", "Move up", self, #selector(moveHostUp))
        Self.configure(downButton, "chevron.down", "Move down", self, #selector(moveHostDown))
        let buttons = NSStackView(views: [addButton, removeButton, upButton, downButton])
        buttons.spacing = 4

        status.textColor = .secondaryLabelColor
        status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        status.maximumNumberOfLines = 3

        let stack = NSStackView(views: [title, scroll, buttons, status])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.heightAnchor.constraint(equalToConstant: 170),
            status.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        refreshButtons()
    }
    required init?(coder: NSCoder) { fatalError() }

    private static func button(_ symbol: String, _ tip: String, _ target: AnyObject, _ action: Selector) -> NSButton {
        let b = NSButton(); configure(b, symbol, tip, target, action); return b
    }
    private static func configure(_ b: NSButton, _ symbol: String, _ tip: String, _ target: AnyObject, _ action: Selector) {
        b.bezelStyle = .smallSquare
        b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        b.imagePosition = .imageOnly
        b.toolTip = tip
        b.target = target
        b.action = action
        b.widthAnchor.constraint(equalToConstant: 26).isActive = true
    }

    func reload(note: String? = nil) {
        Task {
            let loaded = await load()
            records = loaded ?? []
            table.reloadData()
            refreshButtons()
            if let note { status.stringValue = note }
            else if loaded == nil { status.stringValue = "The local Rex server did not answer." }
            else if records.isEmpty { status.stringValue = "No remote hosts yet. Press + and type user@host." }
            else { status.stringValue = "Drag to reorder. Double-click a name or address to change it." }
        }
    }

    private func refreshButtons() {
        let row = table.selectedRow
        removeButton.isEnabled = row >= 0
        upButton.isEnabled = row > 0
        downButton.isEnabled = row >= 0 && row < records.count - 1
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { records.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let column = tableColumn else { return nil }
        let field = NSTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.isEditable = true
        field.lineBreakMode = .byTruncatingTail
        field.delegate = self
        field.identifier = column.identifier
        let record = records[row]
        if column.identifier.rawValue == "label" {
            field.stringValue = record.label
            field.toolTip = record.source.map { "Declared in the Rex server's \($0)" }
        } else {
            field.stringValue = Self.shown(record.endpoint)
        }
        let cell = NSTableCellView()
        cell.addSubview(field)
        cell.textField = field
        field.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
            field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) { refreshButtons() }

    /// ssh://user@host shows as user@host; other schemes as they are.
    private static func shown(_ endpoint: String) -> String {
        endpoint.hasPrefix("ssh://") ? String(endpoint.dropFirst(6)) : endpoint
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        let row = table.row(for: field)
        guard records.indices.contains(row) else { return }
        let record = records[row]
        var label = record.label, endpoint = record.endpoint
        if field.identifier?.rawValue == "label" { label = field.stringValue } else { endpoint = field.stringValue }
        let unchanged = label == record.label && Self.shown(endpoint) == Self.shown(record.endpoint)
        if unchanged { return }
        status.stringValue = "Saving…"
        Task {
            if let error = await edit(record.id, label, endpoint) {
                reload(note: error)
            } else {
                listChanged()
                reload(note: "Saved \(label.trimmingCharacters(in: .whitespaces)).")
            }
        }
    }

    // MARK: Reorder

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        let item = NSPasteboardItem()
        item.setString(String(row), forType: Self.rowType)
        return item
    }

    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
                   proposedDropOperation op: NSTableView.DropOperation) -> NSDragOperation {
        guard info.draggingSource as? NSTableView === table else { return [] }
        if op == .on { tableView.setDropRow(row, dropOperation: .above) }
        return .move
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int,
                   dropOperation: NSTableView.DropOperation) -> Bool {
        guard let text = info.draggingPasteboard.pasteboardItems?.first?.string(forType: Self.rowType),
              let from = Int(text), records.indices.contains(from) else { return false }
        move(from: from, to: from < row ? row - 1 : row)
        return true
    }

    private func move(from: Int, to: Int) {
        guard from != to, records.indices.contains(from), records.indices.contains(to) else { return }
        let record = records.remove(at: from)
        records.insert(record, at: to)
        table.reloadData()
        table.selectRowIndexes([to], byExtendingSelection: false)
        orderChanged(records.map(\.id))
    }

    @objc private func moveHostUp() { let r = table.selectedRow; move(from: r, to: r - 1) }
    @objc private func moveHostDown() { let r = table.selectedRow; move(from: r, to: r + 1) }

    // MARK: Add / remove

    @objc private func addHost() {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "Add a remote host"
        alert.informativeText = "Type user@host (or ssh://user@host:port). ssh must log in without a password prompt. If Rex is missing there, you will be asked before it is installed."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.placeholderString = "user@host"
        alert.accessoryView = field
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            let text = field.stringValue.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { return }
            add(text, step)
        }
    }

    /// Progress of adding or installing, from any thread.
    private var step: @Sendable (AddHostStep) -> Void {
        { [weak self] step in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.show(step) } }
        }
    }

    private func show(_ step: AddHostStep) {
        switch step {
        case .checking(let text), .installing(let text): status.stringValue = text
        case .failed(let reason): status.stringValue = reason
        case .done(let label):
            listChanged()
            reload(note: "Added \(label).")
        case .needsInstall(let endpoint):
            guard let window else { return }
            let alert = NSAlert()
            alert.messageText = "Rex is not installed on \(Self.shown(endpoint))"
            alert.informativeText = "Install it there now? It is installed for this user, without sudo, and starts at boot. Linux only. Rex is downloaded on that machine."
            alert.addButton(withTitle: "Install Rex")
            alert.addButton(withTitle: "Cancel")
            alert.beginSheetModal(for: window) { [weak self] response in
                guard let self else { return }
                if response == .alertFirstButtonReturn { install(endpoint, self.step) }
                else { status.stringValue = "Not added: Rex is not installed on \(Self.shown(endpoint))." }
            }
        }
    }

    @objc private func removeHost() {
        guard let window, records.indices.contains(table.selectedRow) else { return }
        let record = records[table.selectedRow]
        let alert = NSAlert()
        alert.messageText = "Remove \(record.label) from your hosts?"
        alert.informativeText = record.source != nil
            ? "It is declared in the Rex server's \(record.source!); removing it hides it. Nothing on the host changes."
            : "Only the entry in your host list goes. Rex and its sessions on the host keep running; add it again any time."
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            Task {
                let ok = await self.remove(record.id)
                if ok { self.listChanged() }
                self.reload(note: ok ? "Removed \(record.label)." : "Rex did not remove \(record.label).")
            }
        }
    }

    /// dev: the rows as "label endpoint" (host list metadata only).
    var debugRows: [String] { records.map { "\($0.label) \($0.endpoint)" } }
    func debugMove(from: Int, to: Int) { move(from: from, to: to) }
    func debugEdit(row: Int, label: String) async -> String? {
        let r = records[row]
        let error = await edit(r.id, label, r.endpoint)
        if error == nil { listChanged() }
        return error
    }
}
