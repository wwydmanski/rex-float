import AppKit
import RexModel

public protocol TabBarDelegate: AnyObject {
    func tabBarSelect(_ windowID: String)
    func tabBarClose(_ windowID: String)
    /// Drag and drop: put `windowID` just before `beforeWindowID` (nil: at the end).
    func tabBarMove(_ windowID: String, before beforeWindowID: String?)
    func tabBarNewTab()
    func tabBarRename(_ windowID: String, to label: String)
    func tabBarOpenSwitcher()
    func tabBarHidePanel()
    func tabBarOpenActivity()
    func tabBarUpdate()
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
    /// ⌘ is held: each tab shows its ⌘1…⌘9 shortcut (⌘9 is the last tab).
    private var showNumbers = false { didSet { if showNumbers != oldValue { needsDisplay = true } } }
    private var flagsMonitor: Any?
    /// Shows the numbers once ⌘ has been held for a second, so quick ⌘-shortcuts do not flash them.
    private var numbersTimer: Timer?
    /// The activity popover is open: the eye button stays lit.
    public var activityOpen = false { didSet { needsDisplay = true } }
    /// Something needs the user (a blocked or failed program) somewhere: a dot on the eye.
    public var activityBadge: NSColor? { didSet { needsDisplay = true } }
    /// A newer Rex Float is out (or being installed): a button left of the eye says so (nil: none).
    public var updateTitle: String? { didSet { if updateTitle != oldValue { needsDisplay = true; refreshToolTip() } } }
    public var updateToolTip: String? { didSet { refreshToolTip() } }
    /// Kept: a tooltip's owner is not retained by the view.
    private var toolTipText: NSString?
    private var tracking: NSTrackingArea?
    private var editor: NSTextField?
    private var editingWindowID: String?

    public override var isFlipped: Bool { true }
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    public override var mouseDownCanMoveWindow: Bool { false }

    /// While a tab is dragged its index in `tabs` follows the pointer and its pill is drawn at `dragX`.
    private var dragIndex: Int?
    private var dragX: CGFloat = 0

    public func update(_ model: SessionViewModel) {
        if let dragIndex, dragIndex < tabs.count {
            // Keep the order being dragged; take the rest (titles, activity) from the model.
            let byID = Dictionary(model.tabs.map { ($0.windowID, $0) }, uniquingKeysWith: { a, _ in a })
            tabs = tabs.compactMap { byID[$0.windowID] }
            if let dragged = self.tabs.firstIndex(where: { $0.windowID == draggedID }) { self.dragIndex = dragged } else { self.dragIndex = nil }
        } else {
            tabs = model.tabs
        }
        sessionLabel = model.sessionLabel
        hostLabel = model.hostLabel ?? "This Mac"
        needsDisplay = true
    }

    // MARK: Geometry

    private var lightsWidth: CGFloat { 84 }
    /// Left: session name over the host it runs on, like Rex.app (no pill until hovered).
    private var sessionRect: NSRect {
        let text = max(textWidth(sessionLabel, size: 13), textWidth(hostLabel, size: 10))
        let width = min(max(text + 72, 136), 256)
        return NSRect(x: lightsWidth, y: 8, width: width, height: bounds.height - 16)
    }
    private var plusRect: NSRect { NSRect(x: bounds.maxX - 44, y: 12, width: 32, height: bounds.height - 24) }
    private var eyeRect: NSRect { NSRect(x: plusRect.minX - 42, y: 10, width: 36, height: bounds.height - 20) }
    /// Where the activity popover hangs from (in this view's coordinates).
    public var activityAnchor: NSRect { eyeRect }
    private var updateRect: NSRect? {
        guard let updateTitle else { return nil }
        let width = textWidth(updateTitle, size: 12) + 40
        return NSRect(x: eyeRect.minX - 8 - width, y: 14, width: width, height: bounds.height - 28)
    }
    /// The tabs end before the update button, or the eye.
    private var tabsMaxX: CGFloat { updateRect?.minX ?? eyeRect.minX }
    private func tabWidth() -> CGFloat {
        let available = tabsMaxX - sessionRect.maxX - 33
        guard !tabs.isEmpty else { return 180 }
        return max(110, min(260, available / CGFloat(tabs.count) - 6))
    }
    private func tabRect(at index: Int) -> NSRect? {
        guard index >= 0, index < tabs.count else { return nil }
        let width = tabWidth()
        let x = index == dragIndex ? dragX : slotX(index)
        return NSRect(x: x, y: 11, width: width, height: bounds.height - 22)
    }
    /// Tabs start after a divider, so the session selector does not read as the first tab.
    private func slotX(_ index: Int) -> CGFloat { sessionRect.maxX + 25 + CGFloat(index) * (tabWidth() + 6) }
    private func lightRect(_ i: Int) -> NSRect { NSRect(x: 20 + CGFloat(i) * 20, y: bounds.midY - 6, width: 12, height: 12) }
    private func closeRect(in tab: NSRect) -> NSRect { NSRect(x: tab.maxX - 24, y: tab.minY + 5, width: 18, height: tab.height - 10) }

    /// The ⌘-digit that focuses tab `index`, while ⌘ is held: ⌘1…⌘8, and ⌘9 for the last tab.
    private func shortcutNumber(_ index: Int) -> Int? {
        let forced = ProcessInfo.processInfo.environment["REXFLOAT_DEBUG_SHOW_NUMBERS"] == "1"  // dev: screenshots
        guard forced || (showNumbers && NSEvent.modifierFlags.contains(.command)) else { return nil }
        if index == tabs.count - 1 && tabs.count > 8 { return 9 }
        return index < 8 ? index + 1 : nil
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let flagsMonitor { NSEvent.removeMonitor(flagsMonitor); self.flagsMonitor = nil }
        guard window != nil else { return }
        flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
            guard let self else { return event }
            // A ⌘-shortcut typed before the second is up: it was not a pause to look, so no numbers.
            if event.type == .keyDown { numbersTimer?.invalidate(); numbersTimer = nil; return event }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                .subtracting([.capsLock, .numericPad, .function])
            numbersTimer?.invalidate()
            numbersTimer = nil
            showNumbers = false
            if flags == .command && event.window === window {
                numbersTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        let held = NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
                        self.showNumbers = held == .command
                    }
                }
            }
            return event
        }
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        refreshToolTip()
    }

    private func refreshToolTip() {
        removeAllToolTips()
        toolTipText = updateToolTip as NSString?
        if let rect = updateRect, let toolTipText { addToolTip(rect, owner: toolTipText, userData: nil) }
    }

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

        let drawOrder = tabs.indices.filter { $0 != dragIndex } + (dragIndex.map { [$0] } ?? [])
        for index in drawOrder {
            let tab = tabs[index]
            guard let rect = tabRect(at: index) else { continue }
            if index == dragIndex {
                // Opaque pill under the dragged tab so it reads as lifted above the others.
                palette.background.blended(withFraction: 0.12, of: palette.foreground)?.setFill()
                NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
            }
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
            let badge = NSRect(x: textX - 2, y: rect.midY - 11, width: 26, height: 22)
            ProgramIcon.draw(program: tab.program, in: badge.insetBy(dx: 6, dy: 4), tint: palette.foreground.withAlphaComponent(0.75))
            textX += 34
            let number = shortcutNumber(index)
            let showClose = hovered == index && number == nil
            // Right edge, from the outside in: ⌘-number or close button, then the activity dot, then the title.
            var textRight = rect.maxX - (showClose ? 30 : 12)
            if let number {
                let label = "⌘\(number)" as NSString
                let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                                                            .foregroundColor: palette.foreground.withAlphaComponent(0.85)]
                let size = label.size(withAttributes: attrs)
                let pill = NSRect(x: rect.maxX - size.width - 18, y: rect.midY - 9, width: size.width + 10, height: 18)
                palette.foreground.withAlphaComponent(0.14).setFill()
                NSBezierPath(roundedRect: pill, xRadius: 5, yRadius: 5).fill()
                label.draw(at: NSPoint(x: pill.minX + 5, y: pill.midY - size.height / 2), withAttributes: attrs)
                textRight = min(textRight, pill.minX - 6)
            }
            if let color = indicatorColor(tab.activity) {
                color.setFill()
                NSBezierPath(ovalIn: NSRect(x: textRight - 8, y: rect.midY - 4, width: 8, height: 8)).fill()
                textRight -= 16
            }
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
        if let rect = updateRect, let updateTitle {
            // Accent pill, like a call to action: it is the one thing in the bar that is not about Rex.
            NSColor.controlAccentColor.withAlphaComponent(hovered == -4 ? 1 : 0.85).setFill()
            NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
            if let arrow = NSImage(systemSymbolName: "arrow.down.circle.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold)) {
                let tinted = NSImage(size: arrow.size, flipped: false) { frame in
                    arrow.draw(in: frame); NSColor.white.set(); frame.fill(using: .sourceAtop); return true
                }
                tinted.draw(in: NSRect(x: rect.minX + 10, y: rect.midY - arrow.size.height / 2, width: arrow.size.width, height: arrow.size.height),
                            from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
            (updateTitle as NSString).draw(at: NSPoint(x: rect.minX + 29, y: rect.midY - 8),
                                           withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white])
        }
        if let badge = activityBadge {
            badge.setFill()
            NSBezierPath(ovalIn: NSRect(x: eyeRect.maxX - 11, y: eyeRect.minY + 6, width: 7, height: 7)).fill()
        }

        let session = sessionRect
        // A selector, not a tab: ⌃⌄ like a pop-up button, then a divider (highlighted only on hover).
        if hovered == -1 {
            palette.foreground.withAlphaComponent(0.08).setFill()
            NSBezierPath(roundedRect: session, xRadius: 14, yRadius: 14).fill()
        }
        drawSymbol("chevron.up.chevron.down", in: NSRect(x: session.maxX - 24, y: session.midY - 8, width: 16, height: 16),
                   weight: .semibold, size: 9)
        palette.hairline.setFill()
        NSRect(x: session.maxX + 12, y: session.minY + 6, width: 1, height: session.height - 12).fill()
        drawSymbol(hostLabel == "This Mac" ? "laptopcomputer" : "globe",
                   in: NSRect(x: session.minX + 8, y: session.midY - 12, width: 26, height: 24), weight: .regular, size: 17)
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let textX = session.minX + 40
        let textW = session.width - 68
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
        if ProcessInfo.processInfo.environment["REXFLOAT_DEBUG_SHOW_DOTS"] == "1" { return palette.done }  // dev: screenshots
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
        if let rect = updateRect, rect.contains(point) { return (-4, false) }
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
        if index == -4 { delegate?.tabBarUpdate(); return }
        if index == tabs.count { delegate?.tabBarNewTab(); return }
        let tab = tabs[index]
        if result.close { delegate?.tabBarClose(tab.windowID); return }
        if event.clickCount == 2 { beginEditing(index); return }
        if !tab.isActive { delegate?.tabBarSelect(tab.windowID) }
        trackDrag(from: index, start: point)
    }

    private var draggedID: String?

    /// dev: which tab is at a point (debug flags only).
    public func debugTabIndex(at point: NSPoint) -> Int? { hit(point).index }

    /// Drag a tab sideways to reorder; the others make room as it passes their middle.
    private func trackDrag(from index: Int, start: NSPoint) {
        guard let window, tabs.count > 1, let startRect = tabRect(at: index) else { return }
        let grab = start.x - startRect.minX
        let original = tabs.map(\.windowID)
        var dragging = false
        while let event = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            let point = convert(event.locationInWindow, from: nil)
            if event.type == .leftMouseUp { break }
            if !dragging {
                guard abs(point.x - start.x) > 4 else { continue }
                dragging = true
                dragIndex = index
                draggedID = tabs[index].windowID
                hovered = nil
            }
            guard var current = dragIndex else { break }
            let minX = slotX(0), maxX = slotX(tabs.count - 1)
            dragX = min(max(point.x - grab, minX), maxX)
            let center = dragX + tabWidth() / 2
            while current > 0, center <= slotX(current - 1) + tabWidth() / 2 {
                tabs.swapAt(current, current - 1); current -= 1
            }
            while current < tabs.count - 1, center >= slotX(current + 1) + tabWidth() / 2 {
                tabs.swapAt(current, current + 1); current += 1
            }
            dragIndex = current
            needsDisplay = true
        }
        guard dragging, let final = dragIndex else { return }
        dragIndex = nil
        draggedID = nil
        needsDisplay = true
        let order = tabs.map(\.windowID)
        guard order != original else { return }
        let moved = order[final]
        delegate?.tabBarMove(moved, before: final + 1 < order.count ? order[final + 1] : nil)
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
