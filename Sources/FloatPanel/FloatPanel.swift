import AppKit

public enum PanelEdge: String, Codable, Sendable { case center, top, bottom, left, right }
public enum PanelScreen: String, Codable, Sendable { case pointer, activeWindow, menuBar }

public struct PanelLayout: Sendable {
    public var edge: PanelEdge = .center
    public var widthPercent: Double = 80
    public var heightPercent: Double = 80
    public var screen: PanelScreen = .pointer
    public var animate = false
    public var hideOnFocusLoss = false
    public var hideFromSharing = false
    public init() {}
}

/// The floating window: joins every Space including native full screen (F2), keeps keyboard
/// focus without activating the app (F5) and stays in memory so showing it is instant (N6).
@MainActor
public final class FloatPanel: NSPanel {
    public var layout: PanelLayout { didSet { applyStaticSettings() } }
    public private(set) var isPinned = false
    public var onVisibilityChange: ((Bool) -> Void)?
    public var onPinChange: ((Bool) -> Void)?
    /// Where the user dragged or resized the panel to; shown there again (on that screen) next time.
    public var savedFrame: NSRect?
    /// Called after the user moves or resizes the panel, with the new frame (to persist it).
    public var onFrameChange: ((NSRect) -> Void)?
    private var applyingFrame = false
    private var animationToken = 0

    public init(content: NSView, layout: PanelLayout) {
        self.layout = layout
        super.init(contentRect: NSRect(x: 0, y: 0, width: 800, height: 450),
                   styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: true)
        collectionBehavior = [.canJoinAllApplications, .canJoinAllSpaces, .fullScreenAuxiliary]
        isFloatingPanel = true
        level = .statusBar
        hidesOnDeactivate = false
        animationBehavior = .none
        isReleasedWhenClosed = false
        isOpaque = false
        hasShadow = true
        backgroundColor = .clear
        contentView = content
        initialFirstResponder = content
        applyStaticSettings()
        minSize = NSSize(width: 420, height: 260)
        acceptsMouseMovedEvents = true
        for name in [NSWindow.didMoveNotification, NSWindow.didEndLiveResizeNotification] {
            NotificationCenter.default.addObserver(forName: name, object: self, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.userChangedFrame() }
            }
        }
    }

    private func userChangedFrame() {
        guard !applyingFrame, isVisible, alphaValue > 0 else { return }
        savedFrame = frame
        onFrameChange?(frame)
    }

    /// Back to the configured place and size (menu: Reset Panel Position).
    public func resetFrame() {
        savedFrame = nil
        onFrameChange?(.zero)
        if isVisible, let screen = targetScreen() {
            applyingFrame = true
            setFrame(frame(on: screen), display: true)
            applyingFrame = false
        }
    }

    /// The saved frame when it sits on `screen`, else the configured one.
    private func placement(on screen: NSScreen) -> NSRect {
        if let saved = savedFrame, saved.width > 0,
           screen.visibleFrame.contains(NSPoint(x: saved.midX, y: saved.midY)) {
            return saved.intersection(screen.visibleFrame).width >= minSize.width ? saved : frame(on: screen)
        }
        return frame(on: screen)
    }

    /// What receives keystrokes when the panel is shown (the terminal), not the container around it.
    public var focusTarget: NSView?
    /// App shortcuts, asked before any view: they must work whatever has focus (terminal, switcher field…).
    public var shortcutHandler: ((NSEvent) -> Bool)?

    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { false }

    private func applyStaticSettings() {
        sharingType = layout.hideFromSharing ? .none : .readOnly
    }

    /// Orders the panel in once, fully transparent, so the first real show (N6) does not pay for
    /// window server and Metal layer setup. It never becomes key and is gone before the next run loop turn ends.
    public func prewarm() {
        guard !isVisible, let screen = targetScreen() else { return }
        setFrame(placement(on: screen), display: false)
        alphaValue = 0
        ignoresMouseEvents = true
        orderFrontRegardless()
        displayIfNeeded()
        CATransaction.flush()
        orderOut(nil)
        ignoresMouseEvents = false
        alphaValue = 1
    }

    public func togglePinned() {
        isPinned.toggle()
        onPinChange?(isPinned)
    }

    /// Pin shortcut (F6): ⌘⇧P while the panel is key.
    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.type == .keyDown, flags == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "p" {
            togglePinned()
            return true
        }
        if event.type == .keyDown, shortcutHandler?(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: Show / hide

    public func toggle() { isVisible && alphaValue > 0 ? hide() : show() }

    public func show() {
        guard let screen = targetScreen() else { return }
        animationToken += 1
        let target = placement(on: screen)
        applyingFrame = true
        let wasVisible = isVisible
        if layout.animate && !wasVisible {
            setFrame(offscreenFrame(for: target, on: screen), display: false)
            alphaValue = 1
            makeKeyAndOrderFront(nil)
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.12
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                animator().setFrame(target, display: true)
            }, completionHandler: { [weak self] in
                MainActor.assumeIsolated { self?.applyingFrame = false }
            })
        } else {
            setFrame(target, display: false)
            alphaValue = 1
            makeKeyAndOrderFront(nil)
            applyingFrame = false
        }
        if let view = focusTarget ?? contentView { makeFirstResponder(view) }
        onVisibilityChange?(true)
    }

    public func hide() {
        guard isVisible else { return }
        animationToken += 1
        let token = animationToken
        onVisibilityChange?(false)
        guard layout.animate, let screen = screen ?? targetScreen() else {
            orderOut(nil)
            return
        }
        let target = offscreenFrame(for: frame, on: screen)
        let restore = frame
        applyingFrame = true
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.1
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            animator().setFrame(target, display: true)
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.applyingFrame = false
                guard self.animationToken == token else { return }
                self.orderOut(nil)
                self.setFrame(restore, display: false)
            }
        })
    }

    public override func resignKey() {
        super.resignKey()
        if layout.hideOnFocusLoss && !isPinned && isVisible { hide() }
    }

    // MARK: Geometry

    func targetScreen() -> NSScreen? {
        switch layout.screen {
        case .pointer:
            let point = NSEvent.mouseLocation
            return NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main
        case .activeWindow:
            return NSScreen.main ?? NSScreen.screens.first
        case .menuBar:
            return NSScreen.screens.first
        }
    }

    func frame(on screen: NSScreen) -> NSRect {
        let area = screen.visibleFrame
        let width = (area.width * min(max(layout.widthPercent, 10), 100) / 100).rounded()
        let height = (area.height * min(max(layout.heightPercent, 10), 100) / 100).rounded()
        switch layout.edge {
        case .center: return NSRect(x: (area.midX - width / 2).rounded(), y: (area.midY - height / 2).rounded(), width: width, height: height)
        case .top: return NSRect(x: (area.midX - width / 2).rounded(), y: area.maxY - height, width: width, height: height)
        case .bottom: return NSRect(x: (area.midX - width / 2).rounded(), y: area.minY, width: width, height: height)
        case .left: return NSRect(x: area.minX, y: (area.midY - height / 2).rounded(), width: width, height: height)
        case .right: return NSRect(x: area.maxX - width, y: (area.midY - height / 2).rounded(), width: width, height: height)
        }
    }

    func offscreenFrame(for target: NSRect, on screen: NSScreen) -> NSRect {
        var frame = target
        switch layout.edge {
        case .center: break
        case .top: frame.origin.y += frame.height
        case .bottom: frame.origin.y -= frame.height
        case .left: frame.origin.x -= frame.width
        case .right: frame.origin.x += frame.width
        }
        return frame
    }
}
