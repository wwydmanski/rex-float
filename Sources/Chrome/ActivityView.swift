import AppKit
import RexModel

public protocol ActivityDelegate: AnyObject {
    func activityLoad(onItems: @escaping @Sendable (RemoteHost?, [ActivityItem]) -> Void)
    func activityChoose(_ item: ActivityItem)
    func activityDismiss()
}

/// "Show Activity" (Rex.app's eye button): every program that reported a status, in every session,
/// grouped by state, newest first, with a filter at the bottom.
public final class ActivityView: NSView, NSTextFieldDelegate {
    public weak var delegate: ActivityDelegate?
    public var palette = ChromePalette.fallback { didSet { applyPalette() } }
    public static let width: CGFloat = 340

    private let field = NSTextField()
    private let listView = ListView()
    private var items: [String: [ActivityItem]] = [:]  // by host id ("" for this Mac)
    private var rows: [Row] = []
    private var selected = -1
    private var loaded = false
    private var refreshTimer: Timer?

    enum Row {
        case header(String)
        case item(ActivityItem)
        case hint(String)
        var height: CGFloat {
            switch self { case .header: return 26; case .item: return 46; case .hint: return 30 }
        }
    }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 16
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        field.placeholderString = "Filter"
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

    static let fieldHeight: CGFloat = 34
    public override var isFlipped: Bool { true }

    public override func layout() {
        super.layout()
        let listHeight = bounds.height - 8 - Self.fieldHeight - 16
        listView.frame = NSRect(x: 8, y: 8, width: bounds.width - 16, height: max(listHeight, 0))
        field.frame = NSRect(x: 42, y: bounds.height - 8 - Self.fieldHeight + 8, width: bounds.width - 58, height: 20)
    }

    public override func draw(_ dirtyRect: NSRect) {
        let box = NSRect(x: 8, y: bounds.height - 8 - Self.fieldHeight, width: bounds.width - 16, height: Self.fieldHeight)
        palette.foreground.withAlphaComponent(0.08).setFill()
        NSBezierPath(roundedRect: box, xRadius: 11, yRadius: 11).fill()
        SwitcherView.symbol("line.3.horizontal.decrease.circle", at: NSRect(x: 14, y: box.midY - 10, width: 22, height: 20),
                            size: 15, color: palette.foreground.withAlphaComponent(0.6))
    }

    public var preferredHeight: CGFloat {
        8 + max(rows.reduce(0) { $0 + $1.height }, 30) + 8 + Self.fieldHeight + 8
    }

    public func present() {
        field.stringValue = ""
        selected = -1
        if !loaded { rows = [.hint("Loading…")] }
        isHidden = false
        rebuild()
        window?.makeFirstResponder(field)
        reload()
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
    }

    /// A program's state changed: load again soon (changes arriving together make one load).
    public func refreshSoon() {
        guard !isHidden, !refreshPending else { return }
        refreshPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            MainActor.assumeIsolated { self?.refreshPending = false; self?.reload() }
        }
    }
    private var refreshPending = false

    private func reload() {
        delegate?.activityLoad { [weak self] host, items in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, !self.isHidden else { return }
                    self.loaded = true
                    self.items[host?.id ?? ""] = items
                    self.rebuild()
                    if host == nil, ProcessInfo.processInfo.environment["REXFLOAT_DEBUG_ACTIVITY"] == "1" {
                        // dev: when the local list changed, and its count (never titles)
                        print(String(format: "debug: activity local items=%d t=%.2f", items.count, Date().timeIntervalSince1970)); fflush(stdout)
                    }
                }
            }
        }
    }

    public func dismiss() {
        guard !isHidden else { return }
        isHidden = true
        refreshTimer?.invalidate()
        refreshTimer = nil
        delegate?.activityDismiss()
    }

    private func rebuild() {
        let query = field.stringValue.trimmingCharacters(in: .whitespaces)
        let all = items.values.flatMap { $0 }.filter {
            query.isEmpty || "\($0.title) \($0.sessionLabel) \($0.app ?? "")".range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        var result: [Row] = []
        let groups: [(Activity, String)] = [(.blocked, "Needs Input"), (.error, "Failed"), (.working, "Working"), (.done, "Done")]
        for (state, title) in groups {
            let matching = all.filter { $0.state == state }.sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
            guard !matching.isEmpty else { continue }
            result.append(.header(title))
            result.append(contentsOf: matching.map(Row.item))
        }
        if result.isEmpty { result = [.hint(loaded ? "No activity" : "Loading…")] }
        rows = result
        if !rows.indices.contains(selected) || !isItem(selected) { selected = rows.firstIndex(where: { if case .item = $0 { return true }; return false }) ?? -1 }
        listView.needsDisplay = true
        superview?.needsLayout = true
    }

    private func isItem(_ i: Int) -> Bool { if case .item = rows[i] { return true }; return false }

    public func controlTextDidChange(_ notification: Notification) { selected = -1; rebuild() }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveUp(_:)):
            let delta = selector == #selector(NSResponder.moveDown(_:)) ? 1 : -1
            var i = selected + delta
            while rows.indices.contains(i) && !isItem(i) { i += delta }
            if rows.indices.contains(i) { selected = i; listView.needsDisplay = true }
            return true
        case #selector(NSResponder.insertNewline(_:)): choose(selected); return true
        case #selector(NSResponder.cancelOperation(_:)): dismiss(); return true
        default: return false
        }
    }

    fileprivate func choose(_ index: Int) {
        guard rows.indices.contains(index), case .item(let item) = rows[index] else { return }
        dismiss()
        delegate?.activityChoose(item)
    }

    static func age(_ date: Date?) -> String {
        guard let date else { return "" }
        let s = max(Int(Date().timeIntervalSince(date)), 0)
        if s < 60 { return "now" }
        if s < 3600 { return "\(s / 60)m" }
        if s < 86400 { return "\(s / 3600)h" }
        return "\(s / 86400)d"
    }

    final class ListView: NSView {
        weak var owner: ActivityView?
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
                let isSel = index == owner.selected
                switch row {
                case .header(let title):
                    (title as NSString).draw(at: NSPoint(x: 12, y: r.midY - 8), withAttributes: [
                        .font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: p.foreground.withAlphaComponent(0.5)])
                case .hint(let text):
                    (text as NSString).draw(at: NSPoint(x: 12, y: r.midY - 8), withAttributes: [
                        .font: NSFont.systemFont(ofSize: 13), .foregroundColor: p.foreground.withAlphaComponent(0.5)])
                case .item(let item):
                    if isSel {
                        NSColor.controlAccentColor.setFill()
                        NSBezierPath(roundedRect: r, xRadius: 11, yRadius: 11).fill()
                    }
                    let main = isSel ? NSColor.white : p.foreground
                    let dim = isSel ? NSColor.white.withAlphaComponent(0.8) : p.foreground.withAlphaComponent(0.55)
                    let icon = NSRect(x: 10, y: r.midY - 13, width: 26, height: 26)
                    let tint: NSColor = {
                        switch item.state {
                        case .blocked: return p.blocked
                        case .error: return p.error
                        case .working: return p.working
                        default: return p.done
                        }
                    }()
                    tint.withAlphaComponent(0.9).setFill()
                    NSBezierPath(roundedRect: icon, xRadius: 7, yRadius: 7).fill()
                    SwitcherView.symbol(item.title == item.app || item.app == nil ? "terminal" : "sparkle", at: icon, size: 12,
                                        color: .white, weight: .semibold)
                    let style = NSMutableParagraphStyle(); style.lineBreakMode = .byTruncatingTail
                    let age = ActivityView.age(item.updatedAt)
                    let ageAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: dim]
                    let ageWidth = (age as NSString).size(withAttributes: ageAttrs).width
                    (item.title as NSString).draw(in: NSRect(x: 46, y: r.minY + 6, width: r.width - 58, height: 18), withAttributes: [
                        .font: NSFont.systemFont(ofSize: 14, weight: .medium), .foregroundColor: main, .paragraphStyle: style])
                    let subtitle = item.sessionLabel + (item.host.map { " · \($0.label)" } ?? "")
                    (subtitle as NSString).draw(in: NSRect(x: 46, y: r.minY + 25, width: r.width - 66 - ageWidth, height: 16), withAttributes: [
                        .font: NSFont.systemFont(ofSize: 12), .foregroundColor: dim, .paragraphStyle: style])
                    (age as NSString).draw(at: NSPoint(x: r.maxX - ageWidth - 12, y: r.minY + 25), withAttributes: ageAttrs)
                }
            }
        }

        override func mouseDown(with event: NSEvent) {
            guard let owner else { return }
            let y = convert(event.locationInWindow, from: nil).y
            for index in owner.rows.indices where rect(forRow: index).contains(NSPoint(x: 1, y: y)) { owner.choose(index); return }
        }
    }
}
