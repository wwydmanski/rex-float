import AppKit
import RexModel

public protocol TabBarDelegate: AnyObject {
    func tabBarSelect(_ windowID: String)
    func tabBarClose(_ windowID: String)
    func tabBarNewTab()
    func tabBarRename(_ windowID: String, to label: String)
    func tabBarOpenSwitcher()
    func tabBarHidePanel()
    func tabBarOpenActivity()
}

/// The tab strip (F11, F12): one tab per Rex window, with activity indicators from the
/// Program Status Protocol. It only draws the server's model and reports intent.
public final class TabBarView: NSView, NSTextFieldDelegate {
    public weak var delegate: TabBarDelegate?
    public var palette = ChromePalette.fallback { didSet { needsDisplay = true } }
    public static let height: CGFloat = 56

    private var tabs: [TabInfo] = []
    private var sessionLabel = ""
    private var hostLabel = "This Mac"
    private var hovered: Int?
    private var hoveredClose = false
    private var overLights = false
    /// The activity popover is open: the eye button stays lit.
    public var activityOpen = false { didSet { needsDisplay = true } }
    /// Something needs the user (a blocked or failed program) somewhere: a dot on the eye.
    public var activityBadge: NSColor? { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?
    private var editor: NSTextField?
    private var editingWindowID: String?

    public override var isFlipped: Bool { true }
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    public override var mouseDownCanMoveWindow: Bool { false }

    public func update(_ model: SessionViewModel) {
        tabs = model.tabs
        sessionLabel = model.sessionLabel
        hostLabel = model.hostLabel ?? "This Mac"
        needsDisplay = true
    }

    // MARK: Geometry

    private var lightsWidth: CGFloat { 84 }
    /// Left: session name over the host it runs on, like Rex.app (no pill until hovered).
    private var sessionRect: NSRect {
        let text = max(textWidth(sessionLabel, size: 13), textWidth(hostLabel, size: 10))
        let width = min(max(text + 56, 120), 240)
        return NSRect(x: lightsWidth, y: 8, width: width, height: bounds.height - 16)
    }
    private var plusRect: NSRect { NSRect(x: bounds.maxX - 44, y: 12, width: 32, height: bounds.height - 24) }
    private var eyeRect: NSRect { NSRect(x: plusRect.minX - 42, y: 10, width: 36, height: bounds.height - 20) }
    /// Where the activity popover hangs from (in this view's coordinates).
    public var activityAnchor: NSRect { eyeRect }
    private func tabWidth() -> CGFloat {
        let available = eyeRect.minX - sessionRect.maxX - 24
        guard !tabs.isEmpty else { return 180 }
        return max(110, min(260, available / CGFloat(tabs.count) - 6))
    }
    private func tabRect(at index: Int) -> NSRect? {
        guard index >= 0, index < tabs.count else { return nil }
        let width = tabWidth()
        return NSRect(x: sessionRect.maxX + 16 + CGFloat(index) * (width + 6), y: 11, width: width, height: bounds.height - 22)
    }
    private func lightRect(_ i: Int) -> NSRect { NSRect(x: 20 + CGFloat(i) * 20, y: bounds.midY - 6, width: 12, height: 12) }
    private func closeRect(in tab: NSRect) -> NSRect { NSRect(x: tab.maxX - 24, y: tab.minY + 5, width: 18, height: tab.height - 10) }

    private func textWidth(_ text: String, size: CGFloat) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: .medium)]).width
    }

    // MARK: Drawing

    public override func draw(_ dirtyRect: NSRect) {
        palette.chrome.setFill()
        bounds.fill()
        let key = window?.isKeyWindow == true
        for i in 0..<3 {
            let colors = [NSColor(srgbRed: 1, green: 0.37, blue: 0.34, alpha: 1), NSColor(srgbRed: 1, green: 0.74, blue: 0.18, alpha: 1),
                          NSColor(srgbRed: 0.16, green: 0.79, blue: 0.25, alpha: 1)]
            ((key || overLights) ? colors[i] : palette.foreground.withAlphaComponent(0.22)).setFill()
            NSBezierPath(ovalIn: lightRect(i)).fill()
        }

        for (index, tab) in tabs.enumerated() {
            guard let rect = tabRect(at: index) else { continue }
            if tab.isActive {
                palette.foreground.withAlphaComponent(0.10).setFill()
            } else if hovered == index {
                palette.foreground.withAlphaComponent(0.05).setFill()
            } else {
                NSColor.clear.setFill()
            }
            NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()

            var textX = rect.minX + 12
            palette.foreground.withAlphaComponent(0.10).setFill()
            NSBezierPath(roundedRect: NSRect(x: textX - 2, y: rect.midY - 11, width: 26, height: 22), xRadius: 7, yRadius: 7).fill()
            drawSymbol("terminal", in: NSRect(x: textX - 2, y: rect.midY - 11, width: 26, height: 22), weight: .medium, size: 11)
            textX += 34
            if let color = indicatorColor(tab.activity) {
                color.setFill()
                NSBezierPath(ovalIn: NSRect(x: rect.maxX - 38, y: rect.midY - 4, width: 8, height: 8)).fill()
            }
            let showClose = hovered == index
            let textRight = rect.maxX - (showClose ? 28 : 10) - (tab.activity == .idle ? 0 : 14)
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12, weight: tab.isActive ? .semibold : .regular),
                .foregroundColor: tab.isActive ? palette.foreground : palette.foreground.withAlphaComponent(0.65),
                .paragraphStyle: style,
            ]
            if editingWindowID != tab.windowID {
                (tab.title as NSString).draw(in: NSRect(x: textX, y: rect.midY - 8, width: max(textRight - textX, 0), height: 16),
                                             withAttributes: attributes)
            }
            if showClose {
                let close = closeRect(in: rect)
                if hovered == index && hoveredClose {
                    palette.surface(0.18).setFill()
                    NSBezierPath(roundedRect: close, xRadius: 4, yRadius: 4).fill()
                }
                drawSymbol("xmark", in: close, weight: .semibold, size: 8)
            }
        }

        if hovered == tabs.count {
            palette.foreground.withAlphaComponent(0.08).setFill()
            NSBezierPath(roundedRect: plusRect, xRadius: 8, yRadius: 8).fill()
        }
        drawSymbol("plus", in: plusRect, weight: .regular, size: 16)
        if activityOpen || hovered == -3 {
            palette.foreground.withAlphaComponent(activityOpen ? 0.14 : 0.08).setFill()
            NSBezierPath(ovalIn: eyeRect.insetBy(dx: 0, dy: max((eyeRect.height - eyeRect.width) / 2, 0))).fill()
        }
        drawSymbol("eye", in: eyeRect, weight: .medium, size: 15)
        if let badge = activityBadge {
            badge.setFill()
            NSBezierPath(ovalIn: NSRect(x: eyeRect.maxX - 11, y: eyeRect.minY + 6, width: 7, height: 7)).fill()
        }

        let session = sessionRect
        if hovered == -1 {
            palette.foreground.withAlphaComponent(0.08).setFill()
            NSBezierPath(roundedRect: session, xRadius: 14, yRadius: 14).fill()
        }
        drawSymbol(hostLabel == "This Mac" ? "laptopcomputer" : "globe",
                   in: NSRect(x: session.minX + 8, y: session.midY - 12, width: 26, height: 24), weight: .regular, size: 17)
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let textX = session.minX + 40
        let textW = session.width - 48
        (sessionLabel as NSString).draw(
            in: NSRect(x: textX, y: session.midY - 15, width: textW, height: 16),
            withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                             .foregroundColor: palette.foreground.withAlphaComponent(0.7), .paragraphStyle: style])
        (hostLabel as NSString).draw(
            in: NSRect(x: textX, y: session.midY + 1, width: textW, height: 13),
            withAttributes: [.font: NSFont.systemFont(ofSize: 10),
                             .foregroundColor: palette.foreground.withAlphaComponent(0.55), .paragraphStyle: style])
    }

    private func drawSymbol(_ name: String, in rect: NSRect, weight: NSFont.Weight, size: CGFloat) {
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size, weight: weight)) else { return }
        let image = NSImage(size: base.size, flipped: false) { frame in
            base.draw(in: frame)
            self.palette.foreground.withAlphaComponent(0.75).set()
            frame.fill(using: .sourceAtop)
            return true
        }
        image.draw(in: NSRect(x: rect.midX - base.size.width / 2, y: rect.midY - base.size.height / 2,
                              width: base.size.width, height: base.size.height),
                   from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    private func indicatorColor(_ activity: Activity) -> NSColor? {
        switch activity {
        case .idle: return nil
        case .working: return palette.working
        case .done: return palette.done
        case .blocked: return palette.blocked
        case .error: return palette.error
        }
    }

    // MARK: Mouse

    public override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
        super.updateTrackingAreas()
    }

    private func overLightsGroup(_ p: NSPoint) -> Bool { NSRect(x: 12, y: bounds.midY - 12, width: 68, height: 24).contains(p) }

    private func hit(_ point: NSPoint) -> (index: Int?, close: Bool) {
        for index in tabs.indices {
            if let rect = tabRect(at: index), rect.contains(point) {
                return (index, closeRect(in: rect).insetBy(dx: -3, dy: -3).contains(point))
            }
        }
        if plusRect.contains(point) { return (tabs.count, false) }
        if eyeRect.contains(point) { return (-3, false) }
        if sessionRect.contains(point) { return (-1, false) }
        return (nil, false)
    }

    public override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let lights = overLightsGroup(point)
        if lights != overLights { overLights = lights; needsDisplay = true }
        let result = hit(point)
        if result.index != hovered || result.close != hoveredClose {
            hovered = result.index
            hoveredClose = result.close
            needsDisplay = true
        }
    }

    public override func mouseExited(with event: NSEvent) {
        hovered = nil
        hoveredClose = false
        overLights = false
        needsDisplay = true
    }

    public override func mouseDown(with event: NSEvent) {
        if editor != nil { finishEditing(commit: true) }
        let point = convert(event.locationInWindow, from: nil)
        if lightRect(0).insetBy(dx: -4, dy: -4).contains(point) { delegate?.tabBarHidePanel(); return }
        let result = hit(point)
        guard let index = result.index else {
            // Empty part of the bar: move the panel, like a title bar. Double-click does nothing.
            if let window { window.performDrag(with: event) }
            return
        }
        if index == -1 { delegate?.tabBarOpenSwitcher(); return }
        if index == -3 { delegate?.tabBarOpenActivity(); return }
        if index == tabs.count { delegate?.tabBarNewTab(); return }
        let tab = tabs[index]
        if result.close { delegate?.tabBarClose(tab.windowID); return }
        if event.clickCount == 2 { beginEditing(index); return }
        if !tab.isActive { delegate?.tabBarSelect(tab.windowID) }
    }

    public override func otherMouseUp(with event: NSEvent) {
        if let index = hit(convert(event.locationInWindow, from: nil)).index, index >= 0, index < tabs.count {
            delegate?.tabBarClose(tabs[index].windowID)
        }
    }

    // MARK: Rename (F12)

    private func beginEditing(_ index: Int) {
        guard let rect = tabRect(at: index) else { return }
        let field = NSTextField(frame: NSRect(x: rect.minX + 6, y: rect.midY - 10, width: rect.width - 12, height: 20))
        field.stringValue = tabs[index].customLabel ?? tabs[index].title
        field.font = .systemFont(ofSize: 12)
        field.textColor = palette.foreground
        field.backgroundColor = palette.foreground.withAlphaComponent(0.12)
        field.isBordered = false
        field.focusRingType = .none
        field.delegate = self
        editingWindowID = tabs[index].windowID
        editor = field
        addSubview(field)
        window?.makeFirstResponder(field)
        field.selectText(nil)
        needsDisplay = true
    }

    private func finishEditing(commit: Bool) {
        guard let field = editor, let id = editingWindowID else { return }
        let text = field.stringValue
        editor = nil
        editingWindowID = nil
        field.removeFromSuperview()
        if commit { delegate?.tabBarRename(id, to: text) }
        needsDisplay = true
        // hand focus back to whatever view the panel keeps for typing
        window?.makeFirstResponder(window?.initialFirstResponder)
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) { finishEditing(commit: true); return true }
        if selector == #selector(NSResponder.cancelOperation(_:)) { finishEditing(commit: false); return true }
        return false
    }

    public func controlTextDidEndEditing(_ notification: Notification) {
        if editor != nil { finishEditing(commit: true) }
    }
}
