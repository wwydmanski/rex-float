import AppKit
import RexModel

public protocol SwitcherDelegate: AnyObject {
    func switcherChoose(_ session: SessionSummary)
    func switcherCreate(label: String?, host: RemoteHost?)
    /// `user@host` typed in "Add Remote Host…": check it and add it, reporting each step.
    func switcherAddHost(destination: String, update: @escaping @Sendable (AddHostStep) -> Void)
    /// The user chose to install Rex on a host that does not have it.
    func switcherInstallHost(endpoint: String, update: @escaping @Sendable (AddHostStep) -> Void)
    func switcherDismiss()
    /// Calls `onGroup` for This Mac first, then for each remote host as it answers.
    func switcherLoad(onGroup: @escaping @Sendable (HostGroup) -> Void)
    /// A host header was dragged to a new place: the remote hosts' IDs in their new order.
    func switcherReorderHosts(_ ids: [String])
}

/// Session switcher (F9, ⌘K), drawn like Rex.app's popover: filter field, sessions grouped by host
/// with ⌘1…⌘9, "New Session" and "Add Remote Host…".
public final class SwitcherView: NSView, NSTextFieldDelegate {
    public weak var delegate: SwitcherDelegate?
    public var palette = ChromePalette.fallback { didSet { applyPalette() } }
    public var currentSessionID = ""
    /// nil while a local session is shown.
    public var currentHostID: String?
    public static let width: CGFloat = 330

    private let field = NSTextField()
    private let listView = ListView()
    private var groups: [HostGroup] = []
    private var rows: [Row] = []
    private var selected = 0
    private var addingHost = false
    private var hostStep: AddHostStep?
    private var userMoved = false

    enum Row {
        case header(HostGroup)
        case session(SessionSummary, shortcut: Int?)
        case create(label: String, host: RemoteHost?)
        case separator
        case newSession
        case addHost
        case hint(String)
        /// A host that could not be reached: the reason, and choosing it tries again.
        case retry(String)
        /// Install Rex on this endpoint (shown when ssh works but Rex is missing there).
        case installHost(String)
        var selectable: Bool {
            switch self { case .session, .create, .newSession, .addHost, .retry, .installHost: return true; default: return false }
        }
        var height: CGFloat {
            switch self {
            case .separator: return 9
            case .header: return 30
            // Long messages (ssh's reasons) wrap: roughly 48 characters per line at this width.
            case .hint(let text): return 24 + CGFloat(min((text.count - 1) / 48, 3)) * 16
            default: return 31
            }
        }
    }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 16
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        layer?.shadowOpacity = 0.4
        layer?.shadowRadius = 18
        layer?.shadowOffset = CGSize(width: 0, height: -6)
        field.placeholderString = "Filter or create…"
        field.isBordered = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 14)
        field.drawsBackground = false
        field.delegate = self
        addSubview(field)
        listView.owner = self
        addSubview(listView)
        applyPalette()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func applyPalette() {
        layer?.backgroundColor = palette.background.blended(withFraction: 0.6, of: .black)?.withAlphaComponent(0.97).cgColor
        layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        field.textColor = palette.foreground
        listView.needsDisplay = true
        needsDisplay = true
    }

    static let fieldHeight: CGFloat = 36
    public override func layout() {
        super.layout()
        field.frame = NSRect(x: 44, y: bounds.height - 10 - Self.fieldHeight + 6, width: bounds.width - 60, height: 24)
        listView.frame = NSRect(x: 8, y: 6, width: bounds.width - 20, height: bounds.height - 10 - Self.fieldHeight - 8)
    }

    public override func draw(_ dirtyRect: NSRect) {
        let box = NSRect(x: 8, y: bounds.height - 10 - Self.fieldHeight, width: bounds.width - 16, height: Self.fieldHeight)
        palette.foreground.withAlphaComponent(0.10).setFill()
        NSBezierPath(roundedRect: box, xRadius: 11, yRadius: 11).fill()
        Self.symbol(addingHost ? "globe" : "magnifyingglass", at: NSRect(x: 16, y: box.midY - 10, width: 22, height: 20),
                    size: 14, color: palette.foreground.withAlphaComponent(0.6))
    }

    static func symbol(_ name: String, at rect: NSRect, size: CGFloat, color: NSColor, weight: NSFont.Weight = .regular) {
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size, weight: weight)) else { return }
        let tinted = NSImage(size: base.size, flipped: false) { f in
            base.draw(in: f); color.set(); f.fill(using: .sourceAtop); return true
        }
        tinted.draw(in: NSRect(x: rect.midX - base.size.width / 2, y: rect.midY - base.size.height / 2,
                               width: base.size.width, height: base.size.height),
                    from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    public func present() {
        addingHost = false
        hostStep = nil
        field.placeholderString = "Filter or create…"
        field.stringValue = ""
        selected = -1
        userMoved = false
        // Show what was known last time at once; the refresh replaces it.
        isHidden = false
        window?.makeFirstResponder(field)
        reload()
    }

    /// Lists every host again (on open, and from a host's Retry row).
    private func reload() {
        groups = groups.map { var g = $0; g.loading = true; if g.error != nil { g.error = nil; g.sessions = [] }; return g }
        rebuild()
        delegate?.switcherLoad { [weak self] group in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, !self.isHidden else { return }
                    if let i = self.groups.firstIndex(where: { $0.host?.id == group.host?.id }) {
                        var merged = group
                        if group.loading && !self.groups[i].sessions.isEmpty { merged.sessions = self.groups[i].sessions }
                        self.groups[i] = merged
                    }
                    else { self.groups.append(group) }
                    self.rebuild()
                }
            }
        }
    }

    /// The host list changed elsewhere (Settings): forget the cached remote groups.
    public func hostsChanged() { groups.removeAll { $0.host != nil } }

    /// This Mac first, then the remote hosts in the user's order.
    private func sortGroups() {
        groups = groups.filter { $0.host == nil } + HostOrder.shared.sorted(groups.filter { $0.host != nil }, id: { $0.host?.id })
    }

    /// Moves the dragged host to where `target` is now; true when the order changed.
    fileprivate func moveHost(_ id: String, to target: String) -> Bool {
        var remote = groups.compactMap { $0.host?.id }
        guard id != target, let from = remote.firstIndex(of: id), let to = remote.firstIndex(of: target) else { return false }
        remote.remove(at: from)
        remote.insert(id, at: to)
        HostOrder.shared.ids = remote
        rebuild()
        return true
    }

    /// dev: what a drag of one host header onto another does.
    public func debugDragHost(_ id: String, onto target: String) { if moveHost(id, to: target) { hostReorderEnded() } }
    /// dev: the group titles in display order.
    public var debugGroupTitles: [String] { groups.map(\.title) }

    fileprivate func hostReorderEnded() {
        delegate?.switcherReorderHosts(groups.compactMap { $0.host?.id })
    }

    /// The group a row belongs to (the nearest header above it).
    fileprivate func group(atRow index: Int) -> HostGroup? {
        guard rows.indices.contains(index) else { return nil }
        for i in stride(from: index, through: 0, by: -1) {
            if case .header(let g) = rows[i] { return g }
            if case .separator = rows[i] { return nil }
        }
        return nil
    }

    public func dismiss() {
        guard !isHidden else { return }
        isHidden = true
        delegate?.switcherDismiss()
    }

    private func rebuild() {
        needsDisplay = true
        if addingHost {
            switch hostStep {
            case nil: rows = [.hint("Type user@host (or ssh://user@host:port), then Return."),
                              .hint("Rex is installed there if it is missing.")]
            case .checking(let text), .installing(let text): rows = [.hint(text)]
            case .needsInstall(let endpoint):
                rows = [.hint("Rex is not installed there yet."), .installHost(endpoint),
                        .hint("For this user, no sudo; starts at boot. Linux only.")]
            case .failed(let reason): rows = [.hint(reason), .hint("Fix it, then press Return to try again.")]
            case .done: rows = []
            }
            selected = rows.firstIndex(where: \.selectable) ?? -1
            listView.needsDisplay = true
            superview?.needsLayout = true
            return
        }
        sortGroups()
        let query = field.stringValue.trimmingCharacters(in: .whitespaces)
        var items: [Row] = []
        var shortcut = 1
        for group in groups {
            let matching = group.sessions.filter {
                query.isEmpty || $0.label.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
            if matching.isEmpty && !query.isEmpty && group.error == nil { continue }
            items.append(.header(group))
            for session in matching {
                items.append(.session(session, shortcut: shortcut <= 9 ? shortcut : nil))
                shortcut += 1
            }
            if group.loading && group.sessions.isEmpty { items.append(.hint("Connecting…")) }
            if let error = group.error { items.append(.retry(error)) }
            if !query.isEmpty && group.error == nil
                && !group.sessions.contains(where: { $0.label.caseInsensitiveCompare(query) == .orderedSame }) {
                items.append(.create(label: query, host: group.host))
            }
        }
        items.append(.separator)
        items.append(.newSession)
        items.append(.separator)
        items.append(.addHost)
        rows = items
        if !userMoved || !rows.indices.contains(selected) || !rows[selected].selectable {
            // Start on the current session when nothing is typed, like Rex.app.
            let current = query.isEmpty ? rows.firstIndex(where: {
                if case .session(let s, _) = $0 { return s.id == currentSessionID && s.host?.id == currentHostID }; return false }) : nil
            selected = current ?? rows.firstIndex(where: { $0.selectable }) ?? -1
        }
        listView.needsDisplay = true
        superview?.needsLayout = true
    }

    /// Height the popover wants for its current rows.
    public var preferredHeight: CGFloat {
        10 + Self.fieldHeight + 8 + rows.reduce(0) { $0 + $1.height } + 6
    }

    public func controlTextDidChange(_ notification: Notification) { selected = -1; userMoved = false; rebuild() }

    private func move(_ delta: Int) {
        var i = selected + delta
        while rows.indices.contains(i) && !rows[i].selectable { i += delta }
        if rows.indices.contains(i) { selected = i; userMoved = true; listView.needsDisplay = true }
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)): move(1); return true
        case #selector(NSResponder.moveUp(_:)): move(-1); return true
        case #selector(NSResponder.insertNewline(_:)):
            if addingHost {
                if rows.indices.contains(selected), case .installHost = rows[selected] { choose(selected); return true }
                if case .checking = hostStep { return true }
                if case .installing = hostStep { return true }
                let text = field.stringValue.trimmingCharacters(in: .whitespaces)
                if !text.isEmpty { delegate?.switcherAddHost(destination: text, update: hostUpdate()) }
            } else { choose(selected) }
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            if addingHost { present() } else { dismiss() }
            return true
        default: return false
        }
    }

    /// ⌘1…⌘9 while the switcher is open.
    public func chooseShortcut(_ number: Int) -> Bool {
        for (i, row) in rows.enumerated() {
            if case .session(_, let s) = row, s == number { choose(i); return true }
        }
        return false
    }

    /// Delivers add-host steps on the main thread; done goes back to the list, where the host now is.
    private func hostUpdate() -> @Sendable (AddHostStep) -> Void {
        { [weak self] step in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.addingHost else { return }
                    self.hostStep = step
                    if case .done = step {
                        self.addingHost = false
                        self.hostStep = nil
                        self.field.stringValue = ""
                        self.field.placeholderString = "Filter or create…"
                        self.reload()
                    } else {
                        self.rebuild()
                    }
                }
            }
        }
    }

    /// dev: type `text` into Add Remote Host and press Return.
    public func debugAddHost(_ text: String) {
        beginAddHost()
        field.stringValue = text
        _ = control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:)))
    }

    fileprivate func beginAddHost() {
        addingHost = true
        hostStep = nil
        field.stringValue = ""
        field.placeholderString = "ssh://user@host"
        rebuild()
        window?.makeFirstResponder(field)
    }

    fileprivate func choose(_ index: Int) {
        guard rows.indices.contains(index) else { return }
        switch rows[index] {
        case .session(let session, _): isHidden = true; delegate?.switcherChoose(session)
        case .create(let label, let host): isHidden = true; delegate?.switcherCreate(label: label, host: host)
        case .newSession: isHidden = true; delegate?.switcherCreate(label: nil, host: nil)
        case .addHost: beginAddHost()
        case .retry: reload()
        case .installHost(let endpoint): delegate?.switcherInstallHost(endpoint: endpoint, update: hostUpdate())
        case .header(let group):
            guard group.error == nil else { return }
            isHidden = true; delegate?.switcherCreate(label: nil, host: group.host)
        default: break
        }
    }

    final class ListView: NSView {
        weak var owner: SwitcherView?
        override var isFlipped: Bool { true }

        func rect(forRow index: Int) -> NSRect {
            guard let owner else { return .zero }
            let y = owner.rows[..<index].reduce(CGFloat(0)) { $0 + $1.height }
            return NSRect(x: 0, y: y, width: bounds.width, height: owner.rows[index].height)
        }

        override func draw(_ dirtyRect: NSRect) {
            guard let owner else { return }
            let p = owner.palette
            for (index, row) in owner.rows.enumerated() {
                let r = rect(forRow: index)
                let isSel = index == owner.selected && row.selectable
                if isSel {
                    NSColor.controlAccentColor.setFill()
                    NSBezierPath(roundedRect: r, xRadius: 10, yRadius: 10).fill()
                }
                let main = isSel ? NSColor.white : p.foreground
                let dim = isSel ? NSColor.white.withAlphaComponent(0.8) : p.foreground.withAlphaComponent(0.5)
                func text(_ s: String, x: CGFloat, size: CGFloat, weight: NSFont.Weight, color: NSColor, width: CGFloat? = nil) {
                    let style = NSMutableParagraphStyle(); style.lineBreakMode = .byTruncatingTail
                    (s as NSString).draw(in: NSRect(x: x, y: r.midY - 9, width: width ?? r.width - x - 12, height: 18),
                                         withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight),
                                                          .foregroundColor: color, .paragraphStyle: style])
                }
                func trailing(_ s: String) {
                    let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 14, weight: .medium), .foregroundColor: dim]
                    let w = (s as NSString).size(withAttributes: attrs).width
                    (s as NSString).draw(at: NSPoint(x: r.maxX - w - 12, y: r.midY - 8), withAttributes: attrs)
                }
                switch row {
                case .header(let group):
                    SwitcherView.symbol(group.host == nil ? "laptopcomputer" : "globe", at: NSRect(x: 6, y: r.midY - 10, width: 22, height: 20), size: 14, color: dim)
                    text(group.title, x: 36, size: 13, weight: .semibold, color: dim)
                    if group.host != nil {  // drag the header to reorder the hosts
                        SwitcherView.symbol("line.3.horizontal", at: NSRect(x: r.maxX - 58, y: r.midY - 10, width: 22, height: 20), size: 11, color: dim.withAlphaComponent(0.6))
                    }
                    if group.error == nil {
                        SwitcherView.symbol("plus.rectangle.on.rectangle", at: NSRect(x: r.maxX - 32, y: r.midY - 10, width: 22, height: 20), size: 13, color: dim)
                    }
                case .session(let s, let shortcut):
                    if s.id == owner.currentSessionID && s.host?.id == owner.currentHostID {
                        SwitcherView.symbol("checkmark", at: NSRect(x: 6, y: r.midY - 10, width: 22, height: 20), size: 13, color: main, weight: .bold)
                    }
                    text(s.label, x: 36, size: 14, weight: .medium, color: main, width: r.width - 90)
                    if let shortcut { trailing("⌘\(shortcut)") }
                case .create(let label, let host):
                    SwitcherView.symbol("plus", at: NSRect(x: 6, y: r.midY - 10, width: 22, height: 20), size: 12, color: main, weight: .semibold)
                    text("Create “\(label)”" + (host.map { " on \($0.label)" } ?? ""), x: 36, size: 14, weight: .medium, color: main)
                case .separator:
                    p.foreground.withAlphaComponent(0.10).setFill()
                    NSRect(x: 8, y: r.midY, width: r.width - 16, height: 1).fill()
                case .retry(let reason):
                    SwitcherView.symbol("arrow.clockwise", at: NSRect(x: 6, y: r.midY - 10, width: 22, height: 20), size: 12, color: main, weight: .semibold)
                    text("Retry", x: 36, size: 14, weight: .medium, color: main, width: 50)
                    text(reason, x: 92, size: 12, weight: .regular, color: dim)
                case .installHost(let endpoint):
                    SwitcherView.symbol("arrow.down.circle", at: NSRect(x: 6, y: r.midY - 10, width: 22, height: 20), size: 13, color: main)
                    text("Install Rex on \(endpoint.replacingOccurrences(of: "ssh://", with: ""))", x: 36, size: 14, weight: .medium, color: main)
                    trailing("↩")
                case .newSession:
                    SwitcherView.symbol("plus.rectangle.on.rectangle", at: NSRect(x: 6, y: r.midY - 10, width: 22, height: 20), size: 13, color: main)
                    text("New Session", x: 36, size: 14, weight: .medium, color: main)
                    trailing("⌘N")
                case .addHost:
                    SwitcherView.symbol("globe", at: NSRect(x: 6, y: r.midY - 10, width: 22, height: 20), size: 14, color: main)
                    SwitcherView.symbol("plus.circle.fill", at: NSRect(x: 19, y: r.midY + 1, width: 10, height: 10), size: 8, color: main)
                    text("Add Remote Host…", x: 36, size: 14, weight: .medium, color: main)
                case .hint(let hint):
                    let style = NSMutableParagraphStyle(); style.lineBreakMode = .byWordWrapping
                    (hint as NSString).draw(in: r.insetBy(dx: 14, dy: 4),
                                            withAttributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: dim, .paragraphStyle: style])
                }
            }
        }

        /// A remote host's header being dragged to reorder the hosts.
        private var dragging: (hostID: String, startY: CGFloat, row: Int, moved: Bool)?

        private func row(at event: NSEvent) -> Int? {
            let y = convert(event.locationInWindow, from: nil).y
            return owner?.rows.indices.first { rect(forRow: $0).contains(NSPoint(x: 1, y: y)) }
        }

        override func mouseDown(with event: NSEvent) {
            guard let owner, let index = row(at: event) else { return }
            if case .header(let group) = owner.rows[index], let id = group.host?.id {
                dragging = (id, convert(event.locationInWindow, from: nil).y, index, false)
                return
            }
            owner.choose(index)
        }

        override func mouseDragged(with event: NSEvent) {
            guard let owner, var drag = dragging else { return }
            let y = convert(event.locationInWindow, from: nil).y
            if !drag.moved && abs(y - drag.startY) < 4 { return }
            drag.moved = true
            dragging = drag
            NSCursor.closedHand.set()
            if let index = row(at: event), let target = owner.group(atRow: index)?.host?.id {
                _ = owner.moveHost(drag.hostID, to: target)
            }
        }

        override func mouseUp(with event: NSEvent) {
            guard let owner, let drag = dragging else { return }
            dragging = nil
            NSCursor.arrow.set()
            if drag.moved { owner.hostReorderEnded() } else { owner.choose(drag.row) }
        }
    }
}
