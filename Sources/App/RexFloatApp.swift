import AppKit
import Carbon.HIToolbox
import Chrome
import FloatPanel
import RexModel
import RexProtocol
import TerminalSurface

/// Receives one session's events on arbitrary threads and routes them to the main thread.
final class SessionBridge: SessionControllerDelegate, @unchecked Sendable {
    weak var app: RexFloatApp?
    weak var slot: SessionSlot?

    func sessionStateChanged(_ state: ConnectionState) {
        DispatchQueue.main.async { [weak app, weak slot] in
            MainActor.assumeIsolated { if let slot { app?.slot(slot, changedState: state) } }
        }
    }
    func sessionModelChanged(_ model: SessionViewModel) {
        DispatchQueue.main.async { [weak app, weak slot] in
            MainActor.assumeIsolated { if let slot { app?.slot(slot, changedModel: model) } }
        }
    }
}

/// One session kept connected: its controller, its panes and what it last showed. Recently used
/// sessions stay live in the background, so switching back to them is instant (no reconnect, no
/// new snapshots, no ssh). Hidden ones give their blocks back and don't render.
@MainActor
final class SessionSlot {
    let controller: SessionController
    let bridge: SessionBridge
    let panes: PanesView
    var model = SessionViewModel.empty
    var state: ConnectionState = .connecting
    var lastUsed = Date()
    var host: RemoteHost?
    var key: String? { model.sessionID.isEmpty ? nil : SessionSlot.key(model.sessionID, model.hostID) }
    static func key(_ id: String, _ hostID: String?) -> String { (hostID ?? "") + "|" + id }

    init(controller: SessionController, bridge: SessionBridge, panes: PanesView) {
        self.controller = controller
        self.bridge = bridge
        self.panes = panes
    }
}

/// Lays out tab bar, panes and the popovers without Auto Layout.
@MainActor
final class ContainerView: NSView {
    let tabBar = TabBarView()
    private(set) var panes = PanesView()
    let switcher = SwitcherView(frame: .zero)
    let activity = ActivityView(frame: .zero)
    let notice = NSTextField(labelWithString: "")
    var palette = ChromePalette.fallback {
        didSet {
            layer?.backgroundColor = palette.chrome.cgColor
            panes.palette = palette
        }
    }
    static let inset: CGFloat = 12

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 450))
        wantsLayer = true
        layer?.cornerRadius = 16
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.10).cgColor
        addSubview(panes)
        addSubview(tabBar)
        notice.alignment = .center
        notice.font = .systemFont(ofSize: 13, weight: .medium)
        notice.textColor = .white
        notice.drawsBackground = true
        notice.backgroundColor = NSColor.black.withAlphaComponent(0.72)
        notice.wantsLayer = true
        notice.layer?.cornerRadius = 6
        notice.isHidden = true
        addSubview(notice)
        switcher.isHidden = true
        addSubview(switcher)
        activity.isHidden = true
        addSubview(activity)
        palette = .fallback
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let barHeight = TabBarView.height
        let inset = Self.inset
        tabBar.frame = NSRect(x: 0, y: bounds.height - barHeight, width: bounds.width, height: barHeight)
        panes.frame = NSRect(x: inset, y: inset, width: bounds.width - 2 * inset, height: bounds.height - barHeight - inset + 2)
        let width = min(SwitcherView.width, bounds.width - 40)
        let height = min(switcher.preferredHeight, bounds.height - barHeight - 16)
        switcher.frame = NSRect(x: min(bounds.width - width - 20, 84), y: bounds.height - barHeight - height + 4, width: width, height: height)
        let aw = min(ActivityView.width, bounds.width - 40)
        let ah = min(activity.preferredHeight, bounds.height - barHeight - 16)
        let anchor = tabBar.activityAnchor
        activity.frame = NSRect(x: min(max(anchor.midX - aw / 2, 20), bounds.width - aw - 12), y: bounds.height - barHeight - ah + 4,
                                width: aw, height: ah)
        if !notice.isHidden { placeNotice() }
    }

    /// Shows another session's panes in place of the current ones.
    func setPanes(_ newPanes: PanesView) {
        guard newPanes !== panes else { return }
        panes.removeFromSuperview()
        panes = newPanes
        newPanes.palette = palette
        addSubview(newPanes, positioned: .below, relativeTo: tabBar)
        needsLayout = true
    }

    func placeNotice() {
        notice.sizeToFit()
        notice.frame.origin = NSPoint(x: (bounds.width - notice.frame.width) / 2,
                                      y: bounds.height - TabBarView.height - notice.frame.height - 16)
    }
}

@main
@MainActor
final class RexFloatApp: NSObject, NSApplicationDelegate, TabBarDelegate, SwitcherDelegate, ActivityDelegate {
    private var panel: FloatPanel!
    private var slots: [SessionSlot] = []
    /// Slots whose session is being destroyed (its last tab closed).
    private var closingSlots: [SessionSlot] = []
    private var activeSlot: SessionSlot?
    private var controller: SessionController? { activeSlot?.controller }
    private var baseSettings = SessionSettings()
    private var container: ContainerView!
    private var stateNotice: String?
    private var model = SessionViewModel.empty
    private var statusItem: NSStatusItem?
    private var toggleHotKey: GlobalHotKey?
    private var toggleItem: NSMenuItem?
    private var settingsWindow: SettingsWindow?
    private var statusLine = NSMenuItem(title: "Connecting…", action: nil, keyEquivalent: "")
    private var pinItem: NSMenuItem?
    private var updateItem: NSMenuItem?
    private let rexVersionItem: NSMenuItem = {
        let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        item.isHidden = true
        return item
    }()
    private var config = Config()
    private var warning: String?
    private var appearanceOverrides = AppearanceOverrides()
    private var appearanceIsDark = true
    private var appearanceObserver: NSKeyValueObservation?

    static func main() {
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        let delegate = RexFloatApp()
        application.delegate = delegate
        application.mainMenu = editMenu()
        withExtendedLifetime(delegate) { application.run() }
    }

    /// An accessory app shows no menu bar, but its main menu still carries the key equivalents: without an Edit menu
    /// ⌘V, ⌘C, ⌘X, ⌘A and ⌘Z never reach text fields (add-host, rename, search). The terminal handles its own first.
    private static func editMenu() -> NSMenu {
        let edit = NSMenu(title: "Edit")
        func item(_ title: String, _ action: String, _ key: String, _ flags: NSEvent.ModifierFlags = .command) {
            let item = NSMenuItem(title: title, action: Selector(action), keyEquivalent: key)
            item.keyEquivalentModifierMask = flags
            edit.addItem(item)
        }
        item("Undo", "undo:", "z")
        item("Redo", "redo:", "z", [.command, .shift])
        edit.addItem(.separator())
        item("Cut", "cut:", "x")
        item("Copy", "copy:", "c")
        item("Paste", "paste:", "v")
        item("Select All", "selectAll:", "a")
        let main = NSMenu()
        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        editItem.submenu = edit
        main.addItem(NSMenuItem(title: "Rex Float", action: nil, keyEquivalent: ""))
        main.addItem(editItem)
        return main
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let loaded = Config.load()
        config = loaded.config
        warning = loaded.warning

        var overrides = AppearanceOverrides()
        defer { appearanceOverrides = overrides }
        overrides.fontFamily = config.fontFamily
        overrides.fontSize = config.fontSize
        overrides.paddingX = config.paddingX
        overrides.paddingY = config.paddingY
        overrides.themeID = config.theme
        overrides.optionAsAlt = config.optionAsAlt
        overrides.rexAppPath = config.rexApp
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        guard GhosttyRuntime.shared.start(configText: RexAppearance.configText(dark: dark, overrides: overrides)) else {
            fail("libghostty could not start")
            return
        }

        var settings = SessionSettings()
        if let socket = config.socket { settings.socketPath = socket }
        baseSettings = settings
        settings.sessionLabel = config.session
        let stored = State.load()
        HostOrder.shared.ids = stored.hostOrder ?? []
        settings.preferredSessionID = stored.lastSessionID
        settings.preferredHost = stored.lastHost

        container = ContainerView()
        container.tabBar.delegate = self
        container.switcher.delegate = self
        container.activity.delegate = self
        let source = RexAppearance.themeSource(dark: dark, overrides: overrides)
        let palette = Self.palette(from: source)
        container.palette = palette
        container.tabBar.palette = palette
        container.switcher.palette = palette
        container.activity.palette = palette

        panel = FloatPanel(content: container, layout: config.layout)
        panel.shortcutHandler = { [weak self] event in self?.handleShortcut(event) ?? false }
        if let f = stored.panelFrame, f.count == 4 { panel.savedFrame = NSRect(x: f[0], y: f[1], width: f[2], height: f[3]) }
        panel.onFrameChange = { frame in State.save(panelFrame: frame == .zero ? nil : frame) }
        panel.onVisibilityChange = { [weak self] visible in self?.visibilityChanged(visible) }
        panel.onPinChange = { [weak self] pinned in self?.pinItem?.state = pinned ? .on : .off }
        activate(makeSlot(settings: settings))

        installOutsideClickMonitor()
        buildMenu()
        Updates.shared.onChange = { [weak self] in self?.updatesChanged() }
        Updates.shared.start()
        registerHotKey()
        appearanceIsDark = Self.isDark
        appearanceObserver = NSApp.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.appearanceChanged() } }
        }

        panel.prewarm()
        ActivitySounds.shared.onStatusChange = { [weak self] in self?.container.activity.refreshSoon() }
        ActivitySounds.shared.start()
        runDebugFlags()
    }

    private static var isDark: Bool { NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }

    /// Light/dark switched (by hand or on schedule): Rex's light or dark theme for the terminals and the chrome.
    private func appearanceChanged(force: Bool = false) {
        let dark = Self.isDark
        guard force || dark != appearanceIsDark else { return }
        appearanceIsDark = dark
        GhosttyRuntime.shared.update(configText: RexAppearance.configText(dark: dark, overrides: appearanceOverrides), dark: dark)
        let palette = Self.palette(from: RexAppearance.themeSource(dark: dark, overrides: appearanceOverrides))
        container.palette = palette
        container.tabBar.palette = palette
        container.switcher.palette = palette
        container.activity.palette = palette
        for slot in slots + closingSlots where slot.panes !== container.panes { slot.panes.palette = palette }
    }

    func applicationWillTerminate(_ notification: Notification) {
        toggleHotKey?.unregister()
        ActivitySounds.shared.stop()
        for slot in slots { slot.controller.setActive(false); slot.controller.stop() }
        HostTunnels.shared.closeAll()
    }

    private func runDebugFlags() {
        let args = CommandLine.arguments
        if args.contains("--measure") {
            DebugDriver.measure(panel: panel) { NSApp.terminate(nil) }
            return
        }
        guard args.contains("--show") || args.contains("--screenshot") || args.contains("--type") else { return }
        panel.show()
        if let text = DebugDriver.value(after: "--type") {
            let decoded = text.replacingOccurrences(of: "\\r", with: "\r")
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [self] in
                MainActor.assumeIsolated {
                    if let terminal = container.panes.focusedTerminal { DebugDriver.type(decoded, into: terminal, window: panel) }
                }
            }
        }
        if args.contains("--activity-bench") {
            // dev: time three loads of the activity list; prints host labels' item counts and times only.
            Task { @MainActor in
                for round in 1...3 {
                    let start = Date()
                    await controller?.listActivity { host, items in
                        print(String(format: "activity-bench: round %d %@ items=%d at %.2fs", round, host?.label ?? "local",
                                     items.count, Date().timeIntervalSince(start))); fflush(stdout)
                    }
                    print(String(format: "activity-bench: round %d done %.2fs", round, Date().timeIntervalSince(start))); fflush(stdout)
                }
            }
        }
        if args.contains("--activity") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [self] in MainActor.assumeIsolated { tabBarOpenActivity() } }
        }
        if let ms = DebugDriver.value(after: "--split") {
            // dev: split the focused pane (right) after a moment, to look at the layout
            _ = ms
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [self] in
                MainActor.assumeIsolated { if let b = model.panes.first(where: \.isFocused)?.blockID { controller?.split(b, .right) } }
            }
        }
        if args.contains("--click-test") {
            // dev: ⌘-click the first cell of the first row (where the test printed a URL).
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [self] in
                MainActor.assumeIsolated {
                    guard let view = container.panes.focusedTerminal else { return }
                    let local = NSPoint(x: 30, y: view.bounds.height - 12)
                    let inWindow = view.convert(local, to: nil)
                    for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        let e = NSEvent.mouseEvent(with: kind, location: inWindow, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
                        print("debug: send", kind.rawValue, "hit", panel.contentView?.hitTest(e.locationInWindow).map { String(describing: type(of: $0)) } ?? "nil")
                        panel.sendEvent(e)
                    }
                }
            }
        }
        if args.contains("--tab-drag-test") {
            // dev: drag the first tab past the second with synthesized mouse events; prints the order (tab indices only).
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [self] in
                MainActor.assumeIsolated {
                    if model.tabs.count < 2 { controller?.newTab(near: nil) }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [self] in
                MainActor.assumeIsolated {
                    let ids = model.tabs.map(\.windowID)
                    let bar = container.tabBar
                    // first tab's middle: just right of the session box; find by scanning for a hit on tab 0
                    var start = NSPoint.zero
                    for x in stride(from: 0, to: bar.bounds.width, by: 4) {
                        let p = NSPoint(x: x, y: bar.bounds.midY)
                        if bar.debugTabIndex(at: p) == 0 { start = NSPoint(x: x + 60, y: p.y); break }
                    }
                    let wn = panel.windowNumber
                    func ev(_ t: NSEvent.EventType, _ p: NSPoint) -> NSEvent {
                        NSEvent.mouseEvent(with: t, location: MainActor.assumeIsolated { bar.convert(p, to: nil) }, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: wn, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
                    }
                    for dx in stride(from: 10, through: 400, by: 30) { panel.postEvent(ev(.leftMouseDragged, NSPoint(x: start.x + CGFloat(dx), y: start.y)), atStart: false) }
                    panel.postEvent(ev(.leftMouseUp, NSPoint(x: start.x + 400, y: start.y)), atStart: false)
                    print("drag: start", start, "tab", bar.debugTabIndex(at: start) ?? -9); fflush(stdout)
                    bar.mouseDown(with: ev(.leftMouseDown, start))
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [self] in
                        MainActor.assumeIsolated {
                            print("drag: before", ids.map { $0.suffix(6) }, "after", model.tabs.map { $0.windowID.suffix(6) }); fflush(stdout)
                        }
                    }
                }
            }
        }
        if args.contains("--move-test") {
            // dev: move and resize like a user would, hide, show: the panel must come back where it was left.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [self] in
                MainActor.assumeIsolated {
                    print("start", panel.frame)
                    panel.setFrame(NSRect(x: 100, y: 120, width: 700, height: 450), display: true)
                    NotificationCenter.default.post(name: NSWindow.didEndLiveResizeNotification, object: panel)
                    panel.hide()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in
                        MainActor.assumeIsolated {
                            panel.show()
                            print("after show", panel.frame, "container", container.frame.size)
                        }
                    }
                }
            }
        }
        if let label = DebugDriver.value(after: "--bench-switch") { benchSwitch(toRemoteLabel: label) }
        if let path = DebugDriver.value(after: "--settings-test") {
            // dev: open Settings, record ⌃⌥R through the recorder with a synthesized key press, screenshot it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [self] in
                MainActor.assumeIsolated {
                    openSettings()
                    guard let window = settingsWindow?.window else { return }
                    func button(_ view: NSView) -> NSButton? {
                        if let b = view as? NSButton, b.title != "Reset" { return b }
                        for sub in view.subviews { if let b = button(sub) { return b } }
                        return nil
                    }
                    button(window.contentView!)?.performClick(nil)
                    let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.control, .option],
                                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                               context: nil, characters: "®", charactersIgnoringModifiers: "r", isARepeat: false, keyCode: 15)!
                    NSApp.sendEvent(key)
                    print("settings-test: stored", State.load().hotkey ?? "nil", "menu", toggleItem?.title ?? "")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                        MainActor.assumeIsolated {
                            print("settings-test: screenshot", DebugDriver.screenshot(of: window, to: path))
                            fflush(stdout)
                            NSApp.terminate(nil)
                        }
                    }
                }
            }
        }
        if let text = DebugDriver.value(after: "--add-host-test") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [self] in
                MainActor.assumeIsolated { openSwitcher(); container.switcher.debugAddHost(text) }
            }
        }
        if let path = DebugDriver.value(after: "--hosts-test") {
            // dev, against a throwaway Rex server only: add three fake hosts, reorder, rename, remove, screenshot.
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard let controller else { print("hosts-test: no controller"); return }
                for name in ["alpha", "beta", "gamma"] { _ = await controller.addHost(destination: "nobody@\(name).invalid") }
                openSettings()
                guard let settings = settingsWindow, let window = settings.window else { return }
                let hosts = settings.hosts
                try? await Task.sleep(nanoseconds: 800_000_000)
                print("hosts-test: rows", hosts.debugRows)
                hosts.debugMove(from: 0, to: 2)
                print("hosts-test: after move", hosts.debugRows, "stored", State.load().hostOrder?.count ?? 0)
                print("hosts-test: edit", await hosts.debugEdit(row: 0, label: "beta-renamed") ?? "ok")
                print("hosts-test: edit dup", await hosts.debugEdit(row: 1, label: "BETA-renamed") ?? "ok")
                hosts.reload()
                try? await Task.sleep(nanoseconds: 800_000_000)
                print("hosts-test: after edit", hosts.debugRows)
                if let records = await controller.hostRecords(), let gamma = records.first(where: { $0.label.hasPrefix("gamma") }) {
                    print("hosts-test: remove gamma", await controller.removeHost(id: gamma.id))
                }
                hosts.reload()
                try? await Task.sleep(nanoseconds: 800_000_000)
                print("hosts-test: after remove", hosts.debugRows)
                print("hosts-test: screenshot", DebugDriver.screenshot(of: window, to: path))
                // The switcher follows the same order; a header drag changes it.
                settings.close()
                panel.show()
                openSwitcher()
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                print("hosts-test: switcher", container.switcher.debugGroupTitles)
                if let records = await controller.hostRecords(), records.count >= 2 {
                    container.switcher.debugDragHost(records[1].id, onto: records[0].id)
                }
                print("hosts-test: switcher after drag", container.switcher.debugGroupTitles,
                      "settings order", (await controller.hostRecords() ?? []).map(\.label))
                print("hosts-test: switcher screenshot", DebugDriver.screenshot(of: panel, to: path + ".switcher.png"))
                fflush(stdout)
                NSApp.terminate(nil)
            }
        }
        if args.contains("--undo-test") {
            // dev, disposable session only: ⌘⇧W closes the active tab, ⌘⇧T brings it back; prints tab labels only.
            func key(_ c: String, _ code: Int) -> NSEvent {
                NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0,
                                 windowNumber: panel.windowNumber, context: nil, characters: c.uppercased(),
                                 charactersIgnoringModifiers: c, isARepeat: false, keyCode: UInt16(code))!
            }
            let tabs = { [self] in model.tabs.map { ($0.isActive ? "*" : "") + $0.title }.joined(separator: ",") }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [self] in
                MainActor.assumeIsolated {
                    print("undo-test: before", tabs())
                    print("undo-test: ⌘⇧W handled", panel.performKeyEquivalent(with: key("w", kVK_ANSI_W)))
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [self] in
                MainActor.assumeIsolated {
                    print("undo-test: closed", tabs())
                    print("undo-test: ⌘⇧T handled", panel.performKeyEquivalent(with: key("t", kVK_ANSI_T)))
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 7) { [self] in
                MainActor.assumeIsolated { print("undo-test: after", tabs()); fflush(stdout) }
            }
        }
        if let list = DebugDriver.value(after: "--drop-test") {
            // dev, disposable session only: drops the given files (colon-separated) on the focused pane after 8 s,
            // through the same path as a real drop. REXFLOAT_DEBUG_DROP=1 prints counts and the result.
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [self] in
                MainActor.assumeIsolated {
                    let files = list.split(separator: ":").map { URL(fileURLWithPath: String($0)) }
                    guard let view = container.panes.focusedTerminal else { print("drop-test: no pane"); return }
                    view.drop(files)
                    print("drop-test: dropped", files.count, "files"); fflush(stdout)
                }
            }
        }
        if args.contains("--scale-test") {
            // dev: breaks the focused pane's layer scale as a display change can, then posts the
            // screen-parameters notification; prints the scales only.
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [self] in
                MainActor.assumeIsolated {
                    guard let view = container.panes.focusedTerminal else { print("scale-test: no pane"); return }
                    view.layer?.contentsScale = 1
                    print("scale-test: broken", view.layer?.contentsScale ?? -1)
                    NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
                    print("scale-test: after notification", view.layer?.contentsScale ?? -1,
                          "window", panel.backingScaleFactor); fflush(stdout)
                }
            }
        }
        if let file = DebugDriver.value(after: "--paste-files-test") {
            // dev: ⌘V with a Finder-style file on the clipboard, Return, then ⌘V with a picture, Return
            // (the clipboard is restored afterwards); prints nothing about the pane's content.
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [self] in
                MainActor.assumeIsolated {
                    guard let view = container.panes.focusedTerminal else { print("paste-files-test: no pane"); return }
                    let board = NSPasteboard.general
                    let saved = (board.pasteboardItems ?? []).map { item in
                        item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
                    }
                    NSApp.activate(ignoringOtherApps: true)
                    panel.makeKeyAndOrderFront(nil)
                    panel.makeFirstResponder(view)
                    let panel: FloatPanel = self.panel, windowNumber = self.panel.windowNumber
                    @MainActor func commandV() {
                        print("paste-files-test: active", NSApp.isActive, "key", panel.isKeyWindow,
                              "responder", panel.firstResponder === view)
                        NSApp.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                                         timestamp: 0, windowNumber: windowNumber, context: nil,
                                                         characters: "v", charactersIgnoringModifiers: "v",
                                                         isARepeat: false, keyCode: 9)!)
                    }
                    board.clearContents()
                    let url = URL(fileURLWithPath: file)
                    board.writeObjects([url as NSURL])
                    board.setString(url.lastPathComponent, forType: .string)   // Finder puts the name too
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {   // activation settles first
                        MainActor.assumeIsolated {
                            commandV()
                            print("paste-files-test: pastes", TerminalView.debugPasteCount)
                        }
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                        MainActor.assumeIsolated { DebugDriver.type("\r", into: view, window: panel) }
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        MainActor.assumeIsolated {
                            let image = NSImage(size: NSSize(width: 4, height: 4))
                            image.lockFocus(); NSColor.systemRed.setFill(); NSRect(x: 0, y: 0, width: 4, height: 4).fill(); image.unlockFocus()
                            board.clearContents()
                            board.writeObjects([image])
                            commandV()
                            print("paste-files-test: pastes", TerminalView.debugPasteCount)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                MainActor.assumeIsolated { DebugDriver.type("\r", into: view, window: panel) }
                            }
                            board.clearContents()
                            board.writeObjects(saved.map { pairs in
                                let item = NSPasteboardItem(); for (type, data) in pairs { item.setData(data, forType: type) }; return item
                            })
                            print("paste-files-test: sent"); fflush(stdout)
                        }
                    }
                }
            }
        }
        if args.contains("--paste-test") {
            // dev: ⌘V as a real key event, into a text field and into the focused pane, with a test string put on
            // the clipboard (the clipboard is restored afterwards); prints only whether each got it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [self] in
                MainActor.assumeIsolated {
                    func say(_ items: Any...) {
                        FileHandle.standardError.write(Data((items.map { "\($0)" }.joined(separator: " ") + "\n").utf8))
                    }
                    say("paste-test: start")
                    let board = NSPasteboard.general
                    let saved = (board.pasteboardItems ?? []).map { item in
                        item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
                    }
                    board.clearContents(); board.setString("rexfloat-paste-test@host.invalid", forType: .string)
                    func commandKey(_ c: String, _ code: UInt16, _ window: NSWindow) {
                        NSApp.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                                         timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                         characters: c, charactersIgnoringModifiers: c,
                                                         isARepeat: false, keyCode: code)!)
                    }
                    let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 300, height: 60),
                                          styleMask: [.titled], backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false
                    for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                        window.standardWindowButton(button)?.isHidden = true
                    }
                    let field = NSTextField(frame: NSRect(x: 10, y: 18, width: 280, height: 24))
                    window.contentView?.addSubview(field)
                    NSApp.activate(ignoringOtherApps: true)
                    window.makeKeyAndOrderFront(nil)
                    window.makeFirstResponder(field)
                    say("paste-test: window up")
                    commandKey("v", 9, window)
                    say("paste-test: text field got it", field.stringValue == "rexfloat-paste-test@host.invalid")
                    commandKey("a", 0, window)
                    commandKey("x", 7, window)
                    say("paste-test: select all + cut", field.stringValue.isEmpty,
                          board.string(forType: .string) == "rexfloat-paste-test@host.invalid")
                    window.close()
                    if let view = container.panes.focusedTerminal {
                        panel.makeKeyAndOrderFront(nil)
                        panel.makeFirstResponder(view)
                        let before = TerminalView.debugPasteCount
                        board.clearContents(); board.setString(" ", forType: .string)
                        commandKey("v", 9, panel)
                        say("paste-test: pane pastes", TerminalView.debugPasteCount - before)
                    } else { say("paste-test: no pane") }
                    board.clearContents()
                    board.writeObjects(saved.map { pairs in
                        let item = NSPasteboardItem(); for (type, data) in pairs { item.setData(data, forType: type) }; return item
                    })
                }
            }
        }
        if let mode = DebugDriver.value(after: "--appearance-test") {
            // dev: switch this process (not the system) to light or dark after a moment, as a system change would.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                MainActor.assumeIsolated { NSApp.appearance = NSAppearance(named: mode == "light" ? .aqua : .darkAqua) }
            }
        }
        if let needle = DebugDriver.value(after: "--search-test") {
            // dev: ⌘F as a real key press, type the needle, Return to the next match; prints only the counter.
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [self] in
                MainActor.assumeIsolated {
                    let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                             windowNumber: panel.windowNumber, context: nil, characters: "f",
                                             charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3)!
                    print("search-test: ⌘F handled", panel.performKeyEquivalent(with: e))
                    guard let bar = container.panes.subviews.compactMap({ ($0 as? PaneCardView)?.searchBar }).first else {
                        print("search-test: no bar"); return
                    }
                    print("search-test: field focused", container.panes.isSearchFocused)
                    bar.setText(needle)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [self] in
                        MainActor.assumeIsolated {
                            print("search-test: after typing", bar.debugCount)
                            _ = container.panes.searchNext(true)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                                MainActor.assumeIsolated { print("search-test: after next", bar.debugCount); fflush(stdout) }
                            }
                        }
                    }
                }
            }
        }
        if args.contains("--bench-tabs") {
            // dev: switch between the first two tabs a few times; time until the shown panes have content.
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                for round in 0..<6 {
                    guard model.tabs.count >= 2, let controller else { print("bench-tabs: need 2 tabs"); break }
                    let target = model.tabs[(round + 1) % 2].windowID
                    let t0 = Date()
                    controller.focusTab(target)
                    while Date().timeIntervalSince(t0) < 5 {
                        if model.tabs.first(where: \.isActive)?.windowID == target, container.panes.shownReady { break }
                        try? await Task.sleep(nanoseconds: 2_000_000)
                    }
                    print(String(format: "bench-tabs: switch %d %.0f ms", round, Date().timeIntervalSince(t0) * 1000))
                    try? await Task.sleep(nanoseconds: 600_000_000)
                }
                fflush(stdout)
                NSApp.terminate(nil)
            }
        }
        if args.contains("--switcher") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [self] in MainActor.assumeIsolated { openSwitcher() } }
        }
        if let n = DebugDriver.value(after: "--press-cmd") {
            // dev: ⌘<n> through the panel, as a real key press would arrive (focus is in the switcher's field)
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [self] in
                MainActor.assumeIsolated {
                    if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                                windowNumber: panel.windowNumber, context: nil, characters: n,
                                                charactersIgnoringModifiers: n, isARepeat: false, keyCode: 0) {
                        print("handled:", panel.performKeyEquivalent(with: e))
                    }
                }
            }
        }
        if let version = DebugDriver.value(after: "--update-button") {
            // dev: show the tab bar's update button as if that version were out (screenshots).
            container.tabBar.updateTitle = "Update to \(version)"
        }
        if let path = DebugDriver.value(after: "--screenshot") {
            DispatchQueue.main.asyncAfter(deadline: .now() + (args.contains("--switcher") || args.contains("--activity") || args.contains("--add-host-test") ? 9.0 : (args.contains("--split") || args.contains("--search-test") || args.contains("--appearance-test") ? 6.0 : 4.0))) { [self] in
                MainActor.assumeIsolated {
                    let ok = DebugDriver.screenshot(of: panel, to: path)
                    print(ok ? "screenshot saved" : "screenshot failed")
                    NSApp.terminate(nil)
                }
            }
        }
    }

    /// dev: time switching to a remote session (cold), back, and to it again (cached). Prints timings only.
    private func benchSwitch(toRemoteLabel label: String) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            let home = activeSlot!
            final class Box: @unchecked Sendable { var remote: SessionSummary?; let lock = NSLock() }
            let box = Box()
            await controller?.listSessions { group in
                if let s = group.sessions.first(where: { $0.label == label && $0.host != nil }) { box.lock.lock(); box.remote = s; box.lock.unlock() }
            }
            guard let remote = box.remote else { print("bench: remote session not found"); NSApp.terminate(nil); return }
            @MainActor func waitShown(_ id: String) async -> Double {
                let start = Date()
                while Date().timeIntervalSince(start) < 30 {
                    if let slot = activeSlot, slot.model.sessionID == id, case .connected = slot.state,
                       !slot.panes.allTerminals.isEmpty, slot.panes.allTerminals.allSatisfy({ $0.alphaValue == 1 }) {
                        return Date().timeIntervalSince(start) * 1000
                    }
                    try? await Task.sleep(nanoseconds: 2_000_000)
                }
                if let slot = activeSlot {
                    print("bench: timeout; active", slot.model.sessionID.suffix(6), slot.state, slot.panes.allTerminals.map(\.alphaValue),
                          "slots", slots.map { String($0.model.sessionID.suffix(6)) })
                }
                return -1
            }
            openSession(id: remote.id, host: remote.host)
            print(String(format: "bench: remote cold %.0f ms", await waitShown(remote.id)))
            openSession(id: home.model.sessionID, host: home.host)
            print(String(format: "bench: back to local (cached) %.0f ms", await waitShown(home.model.sessionID)))
            openSession(id: remote.id, host: remote.host)
            print(String(format: "bench: remote again (cached) %.0f ms", await waitShown(remote.id)))
            NSApp.terminate(nil)
        }
    }

    private func fail(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Rex Float"
        alert.informativeText = message
        alert.runModal()
        NSApp.terminate(nil)
    }

    // MARK: Menu and shortcut

    private func buildMenu() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = StatusIcon.image()
        item.button?.toolTip = "Rex Float"
        let menu = NSMenu()
        menu.addItem(statusLine)
        menu.addItem(rexVersionItem)
        if let warning { menu.addItem(withTitle: warning, action: nil, keyEquivalent: "") }
        menu.addItem(.separator())
        let toggle = NSMenuItem(title: "Toggle Panel", action: #selector(togglePanel), keyEquivalent: "")
        toggle.target = self
        menu.addItem(toggle)
        toggleItem = toggle
        let pin = NSMenuItem(title: "Keep Panel Open (⌘⇧P)", action: #selector(togglePin), keyEquivalent: "")
        pin.target = self
        menu.addItem(pin)
        pinItem = pin
        let reset = NSMenuItem(title: "Reset Panel Position", action: #selector(resetPanelFrame), keyEquivalent: "")
        reset.target = self
        menu.addItem(reset)
        menu.addItem(.separator())
        let settings = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        let update = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
        update.target = self
        menu.addItem(update)
        updateItem = update
        menu.addItem(withTitle: "Quit Rex Float", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu
        statusItem = item
    }

    /// Settings wins over config.json, which wins over the default.
    private var hotkeySpec: String { State.load().hotkey ?? config.hotkey ?? ShortcutText.defaultSpec }

    private func registerHotKey() {
        let spec = hotkeySpec
        if let error = register(spec) { statusLine.title = error }
        toggleItem?.title = "Toggle Panel (\(ShortcutText.display(spec)))"
    }

    /// Registers `spec` as the panel shortcut; returns why it failed (the previous one stays then).
    @discardableResult
    private func register(_ spec: String) -> String? {
        guard let parsed = ShortcutParser.parse(spec) else { return "Invalid shortcut “\(spec)”" }
        let hotKey = toggleHotKey ?? GlobalHotKey(id: 1) { [weak self] in self?.togglePanel() }
        toggleHotKey = hotKey
        let status = hotKey.register(keyCode: parsed.keyCode, modifiers: parsed.modifiers)
        return status == noErr ? nil : "\(ShortcutText.display(spec)) is in use by another app."
    }

    @objc private func openSettings() {
        if settingsWindow == nil {
            let window = SettingsWindow()
            window.current = { [weak self] in self?.hotkeySpec ?? ShortcutText.defaultSpec }
            window.configOverridden = { [weak self] in self?.config.hotkey != nil && State.load().hotkey != nil }
            window.setRecording = { [weak self] recording in
                guard let self else { return }
                if recording { toggleHotKey?.unregister() } else { register(hotkeySpec) }
            }
            window.apply = { [weak self] spec in
                guard let self else { return nil }
                let previous = hotkeySpec
                if let error = register(spec) {
                    register(previous)
                    return error
                }
                State.save(hotkey: spec == (config.hotkey ?? ShortcutText.defaultSpec) ? nil : spec)
                toggleItem?.title = "Toggle Panel (\(ShortcutText.display(spec)))"
                return "Saved. \(ShortcutText.display(spec)) now shows and hides the panel."
            }
            let hosts = window.hosts
            hosts.load = { [weak self] in await self?.controller?.hostRecords() }
            hosts.edit = { [weak self] id, label, endpoint in
                guard let controller = self?.controller else { return "Not connected to Rex." }
                return await controller.editHost(id: id, label: label, endpoint: endpoint)
            }
            hosts.remove = { [weak self] id in await self?.controller?.removeHost(id: id) ?? false }
            hosts.add = { [weak self] text, update in self?.switcherAddHost(destination: text, update: update) }
            hosts.install = { [weak self] endpoint, update in self?.switcherInstallHost(endpoint: endpoint, update: update) }
            hosts.orderChanged = { ids in
                HostOrder.shared.ids = ids
                State.save(hostOrder: ids)
            }
            hosts.listChanged = { [weak self] in self?.container.switcher.hostsChanged() }
            settingsWindow = window
        }
        panel.hide()
        settingsWindow?.present()
    }

    @objc private func togglePanel() { panel.toggle() }
    @objc private func resetPanelFrame() { panel.resetFrame() }

    @objc private func togglePin() {
        panel.togglePinned()
    }

    // MARK: State

    // MARK: Session cache

    private var cacheSize: Int { max(config.sessionCache ?? 5, 1) }
    private var preloadStarted = false
    private var preloading = false

    /// Connects to the first sessions of the switcher (⌘1…⌘5: this Mac first, then remote hosts) in
    /// the background, so the first switch to any of them is instant too.
    private func preload() {
        guard !preloading, let controller else { return }
        preloading = true
        final class Collected: @unchecked Sendable {
            let lock = NSLock(); var groups: [HostGroup] = []
            func add(_ g: HostGroup) {
                lock.lock(); defer { lock.unlock() }
                if let i = groups.firstIndex(where: { $0.host?.id == g.host?.id }) { groups[i] = g } else { groups.append(g) }
            }
        }
        let collected = Collected()
        Task { @MainActor in
            await controller.listSessions { collected.add($0) }
            collected.lock.lock(); let groups = collected.groups; collected.lock.unlock()
            let wanted = groups.flatMap(\.sessions).prefix(cacheSize)
            for session in wanted where !slots.contains(where: { $0.key == SessionSlot.key(session.id, session.host?.id) }) {
                guard slots.count < cacheSize else { break }
                _ = makeSlot(settings: baseSettings, open: (session.id, session.host, nil))
            }
            preloading = false
        }
    }

    private func makeSlot(settings: SessionSettings, open target: (id: String, host: RemoteHost?, focus: String?)? = nil) -> SessionSlot {
        let bridge = SessionBridge()
        let controller = SessionController(settings: settings, delegate: bridge)
        let panes = PanesView()
        let slot = SessionSlot(controller: controller, bridge: bridge, panes: panes)
        slot.host = target?.host ?? settings.preferredHost
        bridge.app = self
        bridge.slot = slot
        panes.controller = controller
        panes.palette = container.palette
        panes.shortcutHandler = { [weak self] event in self?.handleShortcut(event) ?? false }
        panes.onPaneAction = { [weak self] block, action in self?.perform(action, on: block) }
        panes.onFocusPane = { [weak slot] block in
            guard let slot, slot.model.panes.first(where: \.isFocused)?.blockID != block else { return }
            slot.controller.focusBlock(block)
        }
        panes.onResize = { [weak slot] split, ratio in slot?.controller.resizeSplit(split, ratio: ratio) }
        panes.onNotice = { [weak self] text in
            if let text { self?.flash(text) } else { self?.refreshNotice() }
        }
        controller.onSessionResolved = { [weak self, weak slot] id, _, host in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    slot?.host = host
                    if let slot, slot === self?.activeSlot { State.save(lastSessionID: id, host: host) }
                }
            }
        }
        if let target { controller.switchSession(id: target.id, host: target.host, focusBlock: target.focus) }
        controller.start()
        slots.append(slot)
        return slot
    }

    /// Shows a session: from the cache when it is already live, else connects to it.
    private func openSession(id: String, host: RemoteHost?, focusBlock: String? = nil) {
        if let host { ActivitySounds.shared.watch(host: host) }
        let key = SessionSlot.key(id, host?.id)
        if let slot = slots.first(where: { $0.key == key }) {
            activate(slot)
            if let focusBlock { slot.controller.focusBlock(focusBlock) }
            return
        }
        activate(makeSlot(settings: baseSettings, open: (id, host, focusBlock)))
    }

    private func activate(_ slot: SessionSlot) {
        let previous = activeSlot
        if previous !== slot {
            previous?.controller.setActive(false)
            previous?.panes.setVisible(false)
        }
        activeSlot = slot
        slot.lastUsed = Date()
        container.setPanes(slot.panes)
        let visible = panel?.isVisible ?? false
        slot.panes.setVisible(visible)
        slot.controller.setActive(visible)
        if let sid = slot.model.sessionID.isEmpty ? nil : slot.model.sessionID { State.save(lastSessionID: sid, host: slot.host) }
        show(slot.state)
        apply(slot.model)
        evict()
    }

    /// Keeps the most recently used sessions; the rest disconnect.
    private func evict() {
        while slots.count > cacheSize {
            guard let victim = slots.filter({ $0 !== activeSlot }).min(by: { $0.lastUsed < $1.lastUsed }) else { return }
            drop(victim)
        }
    }

    private func drop(_ slot: SessionSlot) {
        slots.removeAll { $0 === slot }
        slot.controller.setActive(false)
        slot.controller.stop()  // its panes finish and hand their terminal views back to the pool
    }

    func slot(_ slot: SessionSlot, changedState state: ConnectionState) {
        slot.state = state
        if ProcessInfo.processInfo.environment["REXFLOAT_DEBUG_STATES"] == "1" {
            print("state", slot.host?.label ?? "local", String(slot.model.sessionID.suffix(6)), state)
        }
        if case .connected = state, !preloadStarted, slot === activeSlot {
            preloadStarted = true
            preload()
        }
        if slot === activeSlot { show(state) }
        if case .connected = state { checkRexVersion(slot) }
    }

    /// Servers whose Rex version was looked at this run (host id, "" for this Mac).
    private var versionChecked: Set<String> = []

    /// Rex Float uses Rex's internal API: a Rex it was not tested with gets a note in the menu, and once per
    /// version a notice in the panel, instead of failing in odd ways later.
    private func checkRexVersion(_ slot: SessionSlot) {
        let key = slot.host?.id ?? ""
        guard versionChecked.insert(key).inserted else { return }
        Task {
            guard let info = await slot.controller.serverVersion() else { versionChecked.remove(key); return }
            let rex = info.rex.split(separator: "-").first.map(String.init) ?? info.rex
            let place = slot.host.map { " on \($0.label)" } ?? ""
            let message: String
            let tested = ProcessInfo.processInfo.environment["REXFLOAT_DEBUG_TESTED_REX"] ?? testedRexVersion  // dev: the notice
            if info.apiRevision < supportedAPIRevision || Updates.isNewer(tested, than: rex) {
                message = "Rex \(info.rex)\(place) is older than Rex Float needs (\(tested)): update Rex."
            } else if Updates.isNewer(rex, than: tested) {
                message = "Rex \(info.rex)\(place) is newer than Rex Float was tested with (\(tested)). If something misbehaves, check for a Rex Float update."
            } else { return }
            rexVersionItem.title = message
            let short = message.components(separatedBy: ". ").first.map { $0.hasSuffix(".") ? $0 : $0 + "." } ?? message
            rexVersionItem.isHidden = false
            let seen = "\(key)@\(info.rex)"
            var stored = State.load().rexVersionsSeen ?? []
            guard !stored.contains(seen) else { return }
            stored.append(seen)
            State.save(rexVersionsSeen: stored)
            flash(short)
        }
    }

    /// A notice over the panes for a few seconds (unless a connection notice is showing).
    private func flash(_ text: String) {
        guard stateNotice == nil else { return }
        container.notice.stringValue = "  \(text)  "
        container.notice.isHidden = false
        container.placeNotice()
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            MainActor.assumeIsolated { self?.refreshNotice() }
        }
    }

    func slot(_ slot: SessionSlot, changedModel model: SessionViewModel) {
        let lostLastTab = !slot.model.tabs.isEmpty && model.tabs.isEmpty
            && !model.sessionID.isEmpty && model.sessionID == slot.model.sessionID
        slot.model = model
        if lostLastTab {
            closeEmptySession(slot)
            return
        }
        // Two slots that ended up on the same session (one fell back): keep one.
        if let key = slot.key, let twin = slots.first(where: { $0 !== slot && $0.key == key }) {
            drop(twin === activeSlot ? slot : twin)
            if twin === activeSlot { return }
        }
        if slot === activeSlot {
            apply(model)
        } else {
            slot.panes.apply(panes: model.panes, splits: model.splits, background: model.background)  // keep its streams in step while hidden
        }
    }

    /// The last tab of a session closed (⌘W, its ✕, or its shell exited): like Rex.app, the session goes
    /// too. The panel moves to the most recently used other session (cached, else listed, else a new one).
    private func closeEmptySession(_ slot: SessionSlot) {
        guard !closingSlots.contains(where: { $0 === slot }) else { return }
        closingSlots.append(slot)
        let sessionID = slot.model.sessionID
        Task { @MainActor in
            if slot === activeSlot {
                if let next = slots.filter({ s in s !== slot && !closingSlots.contains(where: { $0 === s }) }).max(by: { $0.lastUsed < $1.lastUsed }) {
                    activate(next)
                } else {
                    final class Found: @unchecked Sendable { let lock = NSLock(); var local: SessionSummary?; var remote: SessionSummary? }
                    let found = Found()
                    await slot.controller.listSessions { group in
                        found.lock.lock(); defer { found.lock.unlock() }
                        guard let s = group.sessions.first(where: { $0.id != sessionID }) else { return }
                        if group.host == nil { found.local = found.local ?? s } else { found.remote = found.remote ?? s }
                    }
                    found.lock.lock(); let other = found.local ?? found.remote; found.lock.unlock()
                    if let other {
                        openSession(id: other.id, host: other.host)
                    } else if let id = await slot.controller.createSession(label: "session-" + String(UUID().uuidString.prefix(4)).lowercased()) {
                        openSession(id: id, host: nil)
                    }
                }
            }
            await slot.controller.destroySession()
            closingSlots.removeAll { $0 === slot }
            if slot !== activeSlot { drop(slot) }
        }
    }

    func show(_ state: ConnectionState) {
        switch state {
        case .connecting:
            statusLine.title = "Connecting…"
            stateNotice = "Connecting to Rex…"
        case .connected(let label):
            statusLine.title = "Session: \(label)"
            stateNotice = nil
        case .disconnected(let reason):
            statusLine.title = "Disconnected: \(reason)"
            stateNotice = "Disconnected — reconnecting…"
        case .incompatible(let reason):
            statusLine.title = reason
            stateNotice = reason
        }
        refreshNotice()
    }

    func apply(_ model: SessionViewModel) {
        self.model = model
        container.tabBar.update(model)
        container.panes.apply(panes: model.panes, splits: model.splits, background: model.background)
        focusModelPane()
        container.switcher.currentSessionID = model.sessionID
        container.switcher.currentHostID = model.hostID
        refreshNotice()
    }

    private func refreshNotice() {
        let text = stateNotice ?? (model.tabs.isEmpty && !model.sessionID.isEmpty ? "No windows — press ⌘T for a new tab" : nil)
        guard let text else { container.notice.isHidden = true; return }
        container.notice.stringValue = "  \(text)  "
        container.notice.isHidden = false
        container.placeNotice()
    }

    static func palette(from source: [String: Any]?) -> ChromePalette {
        var palette = ChromePalette.fallback
        func color(_ hex: String?) -> NSColor? {
            guard let hex, hex.hasPrefix("#"), hex.count == 7, let value = UInt32(hex.dropFirst(), radix: 16) else { return nil }
            return NSColor(srgbRed: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255,
                           blue: CGFloat(value & 0xFF) / 255, alpha: 1)
        }
        guard let source else { return palette }
        if let c = color(source["background"] as? String) { palette.background = c }
        if let c = color(source["foreground"] as? String) { palette.foreground = c }
        let ansi = source["ansi"] as? [String] ?? []
        if ansi.count >= 16 {
            palette.error = color(ansi[1]) ?? palette.error
            palette.done = color(ansi[2]) ?? palette.done
            palette.working = color(ansi[3]) ?? palette.working
            palette.accent = color(ansi[4]) ?? palette.accent
            palette.blocked = color(ansi[5]) ?? palette.blocked
        }
        return palette
    }

    // MARK: Shortcuts (defaults of Rex for Mac; the server keymap arrives in M3)

    private func handleShortcut(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if flags == .command, !container.switcher.isHidden {
            if let n = Int(key), container.switcher.chooseShortcut(n) { return true }
            if key == "n" { container.switcher.dismiss(); switcherCreate(label: nil, host: nil); return true }
            if key == "k" { container.switcher.dismiss(); return true }
            // ⌘C/⌘V/⌘A and the rest belong to the filter field while a popover is open.
            return false
        }
        if !container.activity.isHidden { return false }
        if flags == .command {
            switch key {
            case "t": controller?.newTab(near: focusedBlock); return true
            case "w":
                if let block = focusedBlock { controller?.closeBlock(block) }
                else if let active = model.tabs.first(where: \.isActive) { controller?.closeTab(active.windowID) }
                return true
            case "d": if let block = focusedBlock { controller?.split(block, .right) }; return true
            case "[": controller?.focusPreviousPane(); return true
            case "]": controller?.focusNextPane(); return true
            case "k": openSwitcher(); return true
            case ",": openSettings(); return true
            case "f": container.panes.openSearch(); return true
            case "g": return container.panes.searchNext(true)
            case "n": switcherCreate(label: nil, host: nil); return true
            case "1", "2", "3", "4", "5", "6", "7", "8", "9":
                guard let number = Int(key), !model.tabs.isEmpty else { return true }
                let index = number == 9 ? model.tabs.count - 1 : number - 1
                if index < model.tabs.count { controller?.focusTab(model.tabs[index].windowID) }
                return true
            default: return false
            }
        }
        if flags == [.command, .option] {
            switch Int(event.keyCode) {
            case kVK_LeftArrow: controller?.focusDirection("left"); return true
            case kVK_RightArrow: controller?.focusDirection("right"); return true
            case kVK_UpArrow: controller?.focusDirection("up"); return true
            case kVK_DownArrow: controller?.focusDirection("down"); return true
            default: break
            }
        }
        if flags == [.command, .shift] {
            switch Int(event.keyCode) {
            case kVK_ANSI_D: if let block = focusedBlock { controller?.split(block, .down) }; return true
            case kVK_ANSI_G: return container.panes.searchNext(false)
            case kVK_Return: if let block = focusedBlock { controller?.toggleZoom(block) }; return true
            case kVK_ANSI_W: if let active = model.tabs.first(where: \.isActive) { controller?.closeTab(active.windowID) }; return true
            case kVK_ANSI_T: controller?.undoClose(); return true
            case kVK_ANSI_RightBracket: controller?.focusNextTab(); return true
            case kVK_ANSI_LeftBracket: controller?.focusPreviousTab(); return true
            default: return false
            }
        }
        if Int(event.keyCode) == kVK_Tab && flags == .control { controller?.focusNextTab(); return true }
        if Int(event.keyCode) == kVK_Tab && flags == [.control, .shift] { controller?.focusPreviousTab(); return true }
        return false
    }

    private func openSwitcher() {
        guard container.switcher.isHidden else { container.switcher.dismiss(); return }
        container.activity.dismiss()
        container.switcher.present()
    }

    private var focusedBlock: String? { model.panes.first(where: \.isFocused)?.blockID ?? model.panes.first?.blockID }

    private func perform(_ action: PaneAction, on block: String) {
        switch action {
        case .splitRight: controller?.split(block, .right)
        case .splitDown: controller?.split(block, .down)
        case .zoom: controller?.toggleZoom(block)
        case .close: controller?.closeBlock(block)
        }
    }

    /// Keyboard goes to the pane the server says is focused, unless a popover is typing.
    private func focusModelPane() {
        guard panel.isKeyWindow || panel.isVisible, container.switcher.isHidden, container.activity.isHidden,
              !container.panes.isSearchFocused,
              let terminal = container.panes.focusedTerminal else { return }
        if panel.firstResponder !== terminal { focusTerminal() }
        for t in container.panes.allTerminals { t.setWindowFocused(panel.isVisible && t === terminal) }
    }

    private func focusTerminal() {
        if let terminal = container.panes.focusedTerminal { panel.makeFirstResponder(terminal) }
    }

    // MARK: ActivityDelegate

    func tabBarUpdate() { Updates.shared.install() }

    private func updatesChanged() {
        let updates = Updates.shared
        container.tabBar.updateTitle = updates.buttonTitle
        container.tabBar.updateToolTip = updates.buttonToolTip
        updateItem?.title = updates.availableVersion.map { "Update to \($0)…" } ?? "Check for Updates…"
    }

    /// The menu bar menu's item: installs a known update, else checks now and says what it found.
    @objc private func checkForUpdates() {
        let updates = Updates.shared
        if updates.availableVersion != nil { updates.install(); return }
        Task {
            let error = await updates.check()
            let alert = NSAlert()
            alert.messageText = "Rex Float"
            if let error {
                alert.informativeText = error
            } else if let version = updates.availableVersion {
                alert.informativeText = "Rex Float \(version) is available (you have \(updates.currentVersion))."
                alert.addButton(withTitle: "Install and Restart")
                alert.addButton(withTitle: "Later")
            } else {
                alert.informativeText = "Rex Float \(updates.currentVersion) is the latest version."
            }
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertFirstButtonReturn, updates.availableVersion != nil { updates.install() }
        }
    }

    func tabBarOpenActivity() {
        guard container.activity.isHidden else { container.activity.dismiss(); return }
        container.switcher.dismiss()
        container.tabBar.activityOpen = true
        container.activity.present()
    }

    func activityLoad(onItems: @escaping @Sendable (RemoteHost?, [ActivityItem]) -> Void) {
        Task { await controller?.listActivity(onItems: onItems) }
    }

    func activityChoose(_ item: ActivityItem) {
        if item.sessionID == model.sessionID && item.host?.id == model.hostID {
            controller?.focusBlock(item.blockID)
        } else {
            openSession(id: item.sessionID, host: item.host, focusBlock: item.blockID)
        }
    }

    func activityDismiss() {
        container.tabBar.activityOpen = false
        focusTerminal()
    }

    // MARK: TabBarDelegate

    func tabBarSelect(_ windowID: String) { controller?.focusTab(windowID); focusTerminal() }
    func tabBarClose(_ windowID: String) { controller?.closeTab(windowID) }
    func tabBarMove(_ windowID: String, before: String?) { controller?.moveTab(windowID, before: before) }
    func tabBarNewTab() { controller?.newTab(near: focusedBlock); focusTerminal() }
    func tabBarRename(_ windowID: String, to label: String) { controller?.renameTab(windowID, to: label) }
    func tabBarOpenSwitcher() { openSwitcher() }
    func tabBarHidePanel() { panel.hide() }

    // MARK: SwitcherDelegate

    func switcherChoose(_ session: SessionSummary) {
        focusTerminal()
        if session.id != model.sessionID || session.host?.id != model.hostID { openSession(id: session.id, host: session.host) }
    }

    func switcherCreate(label: String?, host: RemoteHost?) {
        focusTerminal()
        let name = label ?? "session-" + String(UUID().uuidString.prefix(4)).lowercased()
        Task { @MainActor in
            if let id = await controller?.createSession(label: name, host: host) { openSession(id: id, host: host) }
        }
    }

    func switcherAddHost(destination: String, update: @escaping @Sendable (AddHostStep) -> Void) {
        guard let (endpoint, label) = HostSetup.normalize(destination) else {
            update(.failed("Type user@host, host, or ssh://user@host:port.")); return
        }
        update(.checking("Connecting to \(endpoint.replacingOccurrences(of: "ssh://", with: ""))…"))
        let controller = self.controller
        Task.detached {
            switch HostSetup.check(endpoint) {
            case .failed(let reason): update(.failed(reason))
            case .missing: update(.needsInstall(endpoint))
            case .present:
                let ok = await controller?.addHost(destination: endpoint) ?? false
                update(ok ? .done(label) : .failed("Rex did not accept the host \(label) (is the label taken?)."))
            }
        }
    }

    func switcherInstallHost(endpoint: String, update: @escaping @Sendable (AddHostStep) -> Void) {
        guard let (_, label) = HostSetup.normalize(endpoint) else { return }
        update(.installing("Installing Rex on \(label)… this can take a minute or two."))
        let rexApp = config.rexApp
        Task.detached {
            if let error = HostSetup.install(endpoint, label: label, rexAppPath: rexApp) { update(.failed(error)) }
            else { update(.done(label)) }
        }
    }

    func switcherDismiss() {
        preload()  // new sessions may have appeared
        focusTerminal()
    }

    func switcherReorderHosts(_ ids: [String]) {
        State.save(hostOrder: ids)
        settingsWindow?.reloadHosts()
    }

    func switcherLoad(onGroup: @escaping @Sendable (HostGroup) -> Void) {
        Task { await controller?.listSessions(onGroup: onGroup) }
    }

    private func installOutsideClickMonitor() {
        NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, event.window === self.panel else { return event }
                for popover in [self.container.switcher as NSView, self.container.activity] where !popover.isHidden {
                    let point = popover.convert(event.locationInWindow, from: nil)
                    if popover.bounds.contains(point) { return event }
                    if popover === self.container.switcher { self.container.switcher.dismiss() } else { self.container.activity.dismiss() }
                    return nil
                }
                return event
            }
        }
    }

    private func visibilityChanged(_ visible: Bool) {
        if !visible { container.switcher.dismiss(); container.activity.dismiss() }
        container.panes.setVisible(visible)
        controller?.setActive(visible)
        if visible { focusModelPane() }
    }

}
