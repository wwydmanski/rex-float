import AppKit
import RexModel

public enum PaneAction: Sendable { case splitRight, splitDown, zoom, close }

/// Title strip of one pane, like Rex.app's: the program's own title, or "<program> <directory>",
/// and on the right Split Right (⌘D), Split Down (⌘⇧D), Zoom (⌘⇧↩) and Close (⌘W).
public final class PaneHeaderView: NSView {
    public var palette = ChromePalette.fallback { didSet { refreshButtons(); needsDisplay = true } }
    public static let height: CGFloat = 30
    public var onAction: ((PaneAction) -> Void)?

    private var title: String?
    private var program = ""
    private var directory = ""
    private var focused = false
    private var zoomed = false
    private var hovering = false
    private var tracking: NSTrackingArea?
    private var buttons: [(PaneAction, NSButton)] = []
    public override var isFlipped: Bool { true }
    public override var mouseDownCanMoveWindow: Bool { false }

    public override init(frame: NSRect) {
        super.init(frame: frame)
        let specs: [(PaneAction, String, String)] = [
            (.splitRight, "rectangle.split.2x1", "Split Right  ⌘D"),
            (.splitDown, "rectangle.split.1x2", "Split Down  ⌘⇧D"),
            (.zoom, "arrow.up.left.and.arrow.down.right", "Zoom  ⌘⇧↩"),
            (.close, "xmark", "Close  ⌘W"),
        ]
        for (action, symbol, tip) in specs {
            let button = NSButton(frame: .zero)
            button.isBordered = false
            button.bezelStyle = .regularSquare
            button.imagePosition = .imageOnly
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .regular))
            button.toolTip = tip
            button.target = self
            button.action = #selector(pressed(_:))
            button.tag = buttons.count
            addSubview(button)
            buttons.append((action, button))
        }
        refreshButtons()
    }
    required init?(coder: NSCoder) { fatalError() }

    public func update(_ pane: PaneInfo) {
        title = pane.title
        program = pane.program ?? ""
        directory = pane.directory ?? ""
        focused = pane.isFocused
        zoomed = pane.isZoomed
        if let zoom = buttons.first(where: { $0.0 == .zoom })?.1 {
            let symbol = zoomed ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
            zoom.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .regular))
            zoom.toolTip = zoomed ? "Restore  ⌘⇧↩" : "Zoom  ⌘⇧↩"
        }
        refreshButtons()
        needsDisplay = true
    }

    @objc private func pressed(_ sender: NSButton) {
        guard buttons.indices.contains(sender.tag) else { return }
        onAction?(buttons[sender.tag].0)
    }

    private func refreshButtons() {
        let alpha: CGFloat = hovering ? 0.85 : (focused ? 0.55 : 0.3)
        for (_, button) in buttons { button.contentTintColor = palette.foreground.withAlphaComponent(alpha) }
    }

    public override func layout() {
        super.layout()
        var x = bounds.maxX - 10
        for (_, button) in buttons.reversed() {
            x -= 24
            button.frame = NSRect(x: x, y: (bounds.height - 22) / 2, width: 22, height: 22)
            x -= 2
        }
    }

    public override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
        super.updateTrackingAreas()
    }
    public override func mouseEntered(with event: NSEvent) { hovering = true; refreshButtons() }
    public override func mouseExited(with event: NSEvent) { hovering = false; refreshButtons() }

    public override func draw(_ dirtyRect: NSRect) {
        let strength: CGFloat = focused ? 1 : 0.6
        let kind = ProgramIcon.kind(for: program)
        var symbol = title != nil ? "sparkle" : ProgramIcon.terminal
        if case .symbol(let name) = kind, name != ProgramIcon.terminal,
           NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil { symbol = name }
        if kind == .claude {
            NSGraphicsContext.saveGraphicsState()
            ProgramIcon.drawClaude(in: NSRect(x: 13, y: bounds.midY - 6.5, width: 13, height: 13))
            NSGraphicsContext.restoreGraphicsState()
        } else if let base = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold)) {
            let color = palette.foreground.withAlphaComponent(0.85 * strength)
            let tinted = NSImage(size: base.size, flipped: false) { f in
                base.draw(in: f); color.set(); f.fill(using: .sourceAtop); return true
            }
            tinted.draw(in: NSRect(x: 12, y: bounds.midY - base.size.height / 2, width: base.size.width, height: base.size.height),
                        from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        let x: CGFloat = 32
        let limit = (buttons.first?.1.frame.minX ?? bounds.maxX) - 8 - x
        let style = NSMutableParagraphStyle(); style.lineBreakMode = .byTruncatingTail
        if let title {
            (title as NSString).draw(in: NSRect(x: x, y: bounds.midY - 9, width: max(limit, 0), height: 18), withAttributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .regular),
                .foregroundColor: palette.foreground.withAlphaComponent(strength), .paragraphStyle: style])
            return
        }
        let bold: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .medium),
                                                   .foregroundColor: palette.foreground.withAlphaComponent(strength)]
        let dim: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13),
                                                  .foregroundColor: palette.foreground.withAlphaComponent(0.55 * strength),
                                                  .paragraphStyle: style]
        (program as NSString).draw(at: NSPoint(x: x, y: bounds.midY - 8), withAttributes: bold)
        let w = (program as NSString).size(withAttributes: bold).width
        (directory as NSString).draw(in: NSRect(x: x + w + 6, y: bounds.midY - 8, width: max(limit - w - 6, 0), height: 18), withAttributes: dim)
    }
}
