import AppKit

/// Find bar over a pane (⌘F): a field, "3 of 12", previous/next and close.
/// Return goes to the next match, ⇧Return to the previous one, Esc closes.
public final class SearchBarView: NSView, NSTextFieldDelegate {
    public var palette = ChromePalette.fallback { didSet { applyPalette() } }
    public var onChange: ((String) -> Void)?
    public var onNavigate: ((Bool) -> Void)?
    public var onClose: (() -> Void)?
    public static let size = NSSize(width: 320, height: 32)

    public let field = NSTextField()
    private let count = NSTextField(labelWithString: "")
    private var buttons: [NSButton] = []
    private var total: Int?
    private var selected: Int?
    public override var isFlipped: Bool { true }
    public override var mouseDownCanMoveWindow: Bool { false }

    public override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        field.placeholderString = "Find"
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.delegate = self
        addSubview(field)
        count.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        count.alignment = .right
        addSubview(count)
        for (symbol, tip, tag) in [("chevron.up", "Previous  ⌘⇧G", 0), ("chevron.down", "Next  ⌘G", 1), ("xmark", "Close  Esc", 2)] {
            let button = NSButton(frame: .zero)
            button.isBordered = false
            button.bezelStyle = .regularSquare
            button.imagePosition = .imageOnly
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .regular))
            button.toolTip = tip
            button.tag = tag
            button.target = self
            button.action = #selector(pressed(_:))
            addSubview(button)
            buttons.append(button)
        }
        applyPalette()
    }
    required init?(coder: NSCoder) { fatalError() }

    public var text: String { field.stringValue }
    /// dev: the "3 of 12" counter (no text of the terminal).
    public var debugCount: String { count.stringValue }

    public func setText(_ text: String) {
        field.stringValue = text
        reset()
        onChange?(text)
    }

    public func update(total: Int?) { self.total = total; refreshCount() }
    public func update(selected: Int?) { self.selected = selected; refreshCount() }

    private func reset() { total = nil; selected = nil; refreshCount() }

    private func refreshCount() {
        if field.stringValue.isEmpty { count.stringValue = ""; return }
        switch (selected, total) {
        case let (s?, t?) where t > 0: count.stringValue = "\(s + 1) of \(t)"
        case (_, 0?): count.stringValue = "No matches"
        case let (nil, t?): count.stringValue = "\(t)"
        default: count.stringValue = ""
        }
    }

    private func applyPalette() {
        layer?.backgroundColor = palette.surface(0.10).cgColor
        layer?.borderColor = palette.foreground.withAlphaComponent(0.22).cgColor
        field.textColor = palette.foreground
        count.textColor = palette.foreground.withAlphaComponent(0.55)
        buttons.forEach { $0.contentTintColor = palette.foreground.withAlphaComponent(0.7) }
    }

    public override func layout() {
        super.layout()
        let h = bounds.height, button: CGFloat = 24
        var x = bounds.width - 6
        for b in buttons.reversed() {
            x -= button
            b.frame = NSRect(x: x, y: (h - button) / 2, width: button, height: button)
        }
        count.frame = NSRect(x: x - 82, y: (h - 15) / 2, width: 78, height: 15)
        field.frame = NSRect(x: 10, y: (h - 17) / 2, width: max(count.frame.minX - 14, 0), height: 17)
    }

    @objc private func pressed(_ sender: NSButton) {
        switch sender.tag {
        case 0: onNavigate?(false)
        case 1: onNavigate?(true)
        default: onClose?()
        }
    }

    public func controlTextDidChange(_ obj: Notification) {
        reset()
        onChange?(field.stringValue)
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            onNavigate?(!(NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false))
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            onClose?()
            return true
        default:
            return false
        }
    }
}
