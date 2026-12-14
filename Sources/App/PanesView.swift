import AppKit
import Chrome
import RexModel
import RexProtocol
import TerminalSurface

/// One pane: a rounded card with its header and the mirrored terminal.
@MainActor
final class PaneCardView: NSView {
    let header = PaneHeaderView()
    var terminal: TerminalView
    var palette = ChromePalette.fallback { didSet { applyPalette() } }
    var focused = false { didSet { if focused != oldValue { applyPalette() } } }
    var floating = false { didSet { applyPalette() } }
    var searchBar: SearchBarView?

    init(terminal: TerminalView) {
        self.terminal = terminal
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        addSubview(terminal)
        addSubview(header)
        applyPalette()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func applyPalette() {
        layer?.backgroundColor = palette.background.cgColor
        layer?.borderColor = palette.foreground.withAlphaComponent(focused ? 0.22 : 0.10).cgColor
        header.palette = palette
        searchBar?.palette = palette
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        header.frame = NSRect(x: 0, y: 0, width: bounds.width, height: PaneHeaderView.height)
        terminal.frame = NSRect(x: 0, y: PaneHeaderView.height, width: bounds.width,
                                height: max(bounds.height - PaneHeaderView.height, 0))
        if let bar = searchBar {
            let size = SearchBarView.size
            let width = min(size.width, max(bounds.width - 16, 0))
            bar.frame = NSRect(x: bounds.width - width - 8, y: PaneHeaderView.height + 6, width: width, height: size.height)
        }
    }

    /// Opens the find bar (or focuses it again), seeded with the terminal's selection.
    func openSearch() {
        let bar: SearchBarView
        if let existing = searchBar {
            bar = existing
        } else {
            bar = SearchBarView()
            bar.palette = palette
            bar.onChange = { [weak self] needle in self?.terminal.search(needle) }
            bar.onNavigate = { [weak self] forward in self?.terminal.searchNext(forward) }
            bar.onClose = { [weak self] in self?.closeSearch() }
            terminal.onSearchTotal = { [weak bar] in bar?.update(total: $0) }
            terminal.onSearchSelected = { [weak bar] in bar?.update(selected: $0) }
            addSubview(bar)
            searchBar = bar
            needsLayout = true
        }
        if let selection = terminal.selectedText(), !selection.isEmpty, !selection.contains("\n") {
            bar.setText(selection)
        }
        window?.makeFirstResponder(bar.field)
        bar.field.currentEditor()?.selectAll(nil)
    }

    func closeSearch(refocus: Bool = true) {
        guard let bar = searchBar else { return }
        terminal.endSearch()
        terminal.onSearchTotal = nil
        terminal.onSearchSelected = nil
        bar.removeFromSuperview()
        searchBar = nil
        if refocus { window?.makeFirstResponder(terminal) }
    }
}

/// The border between two panes; dragging it resizes the split on the server.
@MainActor
final class DividerView: NSView {
    var split: SplitInfo
    var onDrag: ((SplitInfo, NSPoint) -> Void)?
    init(split: SplitInfo) { self.split = split; super.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }
    override var mouseDownCanMoveWindow: Bool { false }
    override func resetCursorRects() {
        addCursorRect(bounds, cursor: split.direction == .horizontal ? .resizeLeftRight : .resizeUpDown)
    }
    override func mouseDown(with event: NSEvent) {}
    override func mouseDragged(with event: NSEvent) {
        guard let superview else { return }
        onDrag?(split, superview.convert(event.locationInWindow, from: nil))
    }
}

/// Lays out the active tab's panes exactly as the server's layout says, one stream per terminal.
/// Terminal views are recycled through a pool: a view goes back only after its stream has finished,
/// so no output can reach a view that already shows another block.
@MainActor
final class PanesView: NSView {
    var palette = ChromePalette.fallback { didSet { cards.values.forEach { $0.palette = palette } } }
    weak var controller: SessionController?
    var shortcutHandler: ((NSEvent) -> Bool)?
    var onPaneAction: ((String, PaneAction) -> Void)?
    var onFocusPane: ((String) -> Void)?
    /// A short notice to show over the panes (uploads); nil takes it down.
    var onNotice: ((String?) -> Void)?
    var onResize: ((SplitInfo, Double) -> Void)?

    private(set) var cards: [String: PaneCardView] = [:]
    private var order: [PaneInfo] = []
    private var dividers: [DividerView] = []
    /// Shared by every session's panes: a view is reused only after its stream finished.
    private static var pool: [TerminalView] = []
    private var visible = false
    static let gap: CGFloat = 8

    override var isFlipped: Bool { true }

    var focusedTerminal: TerminalView? {
        order.first(where: \.isFocused).flatMap { cards[$0.blockID]?.terminal } ?? order.first.flatMap { cards[$0.blockID]?.terminal }
    }
    var allTerminals: [TerminalView] { cards.values.map(\.terminal) }

    private var focusedCard: PaneCardView? {
        (order.first(where: \.isFocused) ?? order.first).flatMap { cards[$0.blockID] }
    }
    /// ⌘F: the focused pane's find bar.
    func openSearch() { focusedCard?.openSearch() }
    /// ⌘G / ⌘⇧G: next or previous match in the focused pane; false when it has no find bar.
    func searchNext(_ forward: Bool) -> Bool {
        guard let card = focusedCard, let bar = card.searchBar, !bar.text.isEmpty else { return false }
        card.terminal.searchNext(forward)
        return true
    }
    /// True while a find bar has the keyboard, so the app does not pull focus back to a terminal.
    var isSearchFocused: Bool {
        guard let editor = window?.firstResponder as? NSTextView else { return false }
        return cards.values.contains { $0.searchBar.map { editor.delegate === $0.field } ?? false }
    }
    /// dev: the shown panes all have their stream (content) up.
    var shownReady: Bool { !shownIDs.isEmpty && shownIDs.allSatisfy { cards[$0].map { !$0.isHidden && $0.terminal.alphaValue == 1 } ?? false } }

    /// Panes of the other tabs: streaming, laid out, hidden.
    private var backgroundOrder: [PaneInfo] = []
    private var shownIDs: Set<String> = []

    func apply(panes: [PaneInfo], splits: [SplitInfo], background: [PaneInfo] = []) {
        let wanted = Set(panes.map(\.blockID))
        let keep = wanted.union(background.map(\.blockID))
        shownIDs = wanted
        for (id, card) in cards where !keep.contains(id) {
            cards[id] = nil
            card.closeSearch(refocus: false)
            card.removeFromSuperview()
            card.terminal.paneID = nil
            controller?.closePane(id)  // the view returns to the pool in onFinished
        }
        for pane in panes + background where cards[pane.blockID] == nil && pane.isTerminal {
            guard let terminal = takeTerminal() else { continue }
            let card = PaneCardView(terminal: terminal)
            card.palette = palette
            let id = pane.blockID
            card.header.onAction = { [weak self] action in self?.onPaneAction?(id, action) }
            terminal.paneID = id
            terminal.alphaValue = 0
            terminal.onFocus = { [weak self] in self?.onFocusPane?(id) }
            cards[id] = card
            addSubview(card)
            let sink = terminal
            controller?.openPane(id, onOpened: {
                sink.beginStream()
                DispatchQueue.main.async { sink.alphaValue = 1 }
            }, onFeed: { feed in
                sink.feed(feed)
            }, onFinished: {
                DispatchQueue.main.async { MainActor.assumeIsolated { PanesView.recycle(sink) } }
            })
        }
        backgroundOrder = background.filter { !wanted.contains($0.blockID) }
        for (id, card) in cards {
            let shown = wanted.contains(id)
            if card.isHidden == shown { card.isHidden = !shown }
            card.terminal.setVisible(visible && shown)
        }
        for pane in panes {
            guard let card = cards[pane.blockID] else { continue }
            card.header.update(pane)
            card.focused = pane.isFocused && panes.count > 1
            card.floating = pane.isFloating
        }
        // z-order: tiled first, floating above, in the server's order
        for pane in panes { if let card = cards[pane.blockID] { addSubview(card, positioned: .above, relativeTo: nil) } }
        order = panes
        dividers.forEach { $0.removeFromSuperview() }
        dividers = splits.map { split in
            let divider = DividerView(split: split)
            divider.onDrag = { [weak self] split, point in self?.drag(split, to: point) }
            addSubview(divider)
            return divider
        }
        needsLayout = true
    }

    /// A terminal view from the shared pool (or a new one), wired to this session.
    private func takeTerminal() -> TerminalView? {
        let view: TerminalView
        if let pooled = Self.pool.popLast() {
            view = pooled
        } else {
            view = TerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            guard view.createSurface() else { return nil }
        }
        view.delegate = delegateProxy
        view.shortcutHandler = { [weak self] event in self?.shortcutHandler?(event) ?? false }
        let controller = self.controller
        view.writeHandler = { [weak view, weak controller] data in
            guard let id = view?.paneID else { return }
            controller?.write(data, to: id)
        }
        view.onDropFiles = { [weak self, weak view, weak controller] files in
            // A local pane gets the paths pasted (the view does that); a remote one gets the files.
            guard let self, let controller, controller.isRemote, let id = view?.paneID else { return false }
            self.upload(files, to: id, controller: controller)
            return true
        }
        view.onOpenLink = { [weak view, weak controller] text in
            // Remote session: a file path is on the remote machine, so show it there, in less, beside the pane.
            guard let controller, controller.isRemote, let id = view?.paneID,
                  let file = SessionController.linkedFile(text) else { return false }
            if ProcessInfo.processInfo.environment["REXFLOAT_DEBUG_NOOPEN"] == "1" {
                print("debug: remote file link, line", file.line.map(String.init) ?? "none")  // never the path
                fflush(stdout)
            }
            controller.openFile(file.path, line: file.line, beside: id)
            return true
        }
        return view
    }

    /// Files dropped on a remote pane go to its machine; their paths are typed there once all arrived.
    /// Folders can't go this way (Rex uploads single files), so they are left out with a notice.
    private func upload(_ files: [URL], to blockID: String, controller: SessionController) {
        let regular = files.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
        let skipped = files.count - regular.count
        let skippedNote = skipped == 0 ? "" : " (folders can't be dropped on a remote pane: use rex cp -r)"
        guard !regular.isEmpty else { onNotice?("Nothing uploaded" + skippedNote); return }
        let total = regular.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        let what = regular.count == 1 ? regular[0].lastPathComponent : "\(regular.count) files"
        let slow = total > 1 << 20
        if slow || skipped > 0 { onNotice?("Uploading \(what)…" + skippedNote) }
        if ProcessInfo.processInfo.environment["REXFLOAT_DEBUG_DROP"] == "1" {
            print("drop: uploading", regular.count, "files,", total, "bytes; skipped", skipped); fflush(stdout)  // no names
        }
        controller.upload(regular, to: blockID) { [weak self] failure in
            MainActor.assumeIsolated {
                if ProcessInfo.processInfo.environment["REXFLOAT_DEBUG_DROP"] == "1" {
                    print("drop: result", failure ?? "ok"); fflush(stdout)
                }
                if let failure { self?.onNotice?("Upload of \(what) failed: \(failure)") }
                else if slow && skipped == 0 { self?.onNotice?(nil) }
            }
        }
    }

    private static func recycle(_ view: TerminalView) {
        view.setVisible(false)
        view.onFocus = nil
        Self.pool.append(view)
    }

    private lazy var delegateProxy = SizeProxy(owner: self)

    func setVisible(_ visible: Bool) {
        self.visible = visible
        for (id, card) in cards {
            let terminal = card.terminal
            terminal.setVisible(visible && shownIDs.contains(id))
            terminal.setWindowFocused(visible && terminal === focusedTerminal)
        }
    }

    // MARK: Layout

    private func frame(for rect: UnitRect, floating: Bool) -> NSRect {
        let half = Self.gap / 2
        var f = NSRect(x: rect.x * bounds.width, y: rect.y * bounds.height,
                       width: rect.w * bounds.width, height: rect.h * bounds.height)
        guard !floating else { return f.integral }
        if rect.x > 0.0001 { f.origin.x += half; f.size.width -= half }
        if rect.x + rect.w < 0.9999 { f.size.width -= half }
        if rect.y > 0.0001 { f.origin.y += half; f.size.height -= half }
        if rect.y + rect.h < 0.9999 { f.size.height -= half }
        return f.integral
    }

    override func layout() {
        super.layout()
        for pane in order + backgroundOrder { cards[pane.blockID]?.frame = frame(for: pane.rect, floating: pane.isFloating) }
        for divider in dividers {
            let s = divider.split
            let area = NSRect(x: s.rect.x * bounds.width, y: s.rect.y * bounds.height,
                              width: s.rect.w * bounds.width, height: s.rect.h * bounds.height)
            if s.direction == .horizontal {
                divider.frame = NSRect(x: area.minX + area.width * s.ratio - Self.gap / 2, y: area.minY, width: Self.gap, height: area.height)
            } else {
                divider.frame = NSRect(x: area.minX, y: area.minY + area.height * s.ratio - Self.gap / 2, width: area.width, height: Self.gap)
            }
        }
        window?.invalidateCursorRects(for: self)
    }

    private var lastDragSent = Date.distantPast
    private func drag(_ split: SplitInfo, to point: NSPoint) {
        let p = point
        let area = NSRect(x: split.rect.x * bounds.width, y: split.rect.y * bounds.height,
                          width: split.rect.w * bounds.width, height: split.rect.h * bounds.height)
        let ratio = split.direction == .horizontal ? (p.x - area.minX) / max(area.width, 1) : (p.y - area.minY) / max(area.height, 1)
        // ~60 updates a second is plenty; the server answers each with a new view.
        guard Date().timeIntervalSince(lastDragSent) > 0.016 else { return }
        lastDragSent = Date()
        onResize?(split, Double(ratio))
    }
}

/// Routes each terminal's proposed grid to its block.
@MainActor
final class SizeProxy: TerminalViewDelegate {
    weak var owner: PanesView?
    init(owner: PanesView) { self.owner = owner }
    nonisolated func terminalView(_ view: TerminalView, proposedColumns: Int, rows: Int, cellWidth: Int, cellHeight: Int) {
        MainActor.assumeIsolated {
            guard let id = view.paneID else { return }
            owner?.controller?.resize(id, cols: proposedColumns, rows: rows, cellWidth: cellWidth, cellHeight: cellHeight)
        }
    }
}
