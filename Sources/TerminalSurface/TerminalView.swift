import AppKit
import GhosttyNextKit
import RexProtocol

public protocol TerminalViewDelegate: AnyObject {
    /// The grid that fits the view with the current font, main thread. Report it to the server (F18).
    func terminalView(_ view: TerminalView, proposedColumns: Int, rows: Int, cellWidth: Int, cellHeight: Int)
}

/// One libghostty surface in `MANUAL_MIRROR` mode: it never owns a pty. Rex's server owns the
/// terminal; this view mirrors its snapshot and byte stream and encodes keys, text, paste and mouse.
public final class TerminalView: NSView, NSTextInputClient {
    public weak var delegate: TerminalViewDelegate?
    /// Encoded input for the pty. Called on any thread (same contract as `io_write_cb`), so it must be
    /// thread-safe and must never hop to the main thread synchronously. Set once before use.
    /// Gets key equivalents before the built-in copy/paste; return true when handled (tabs, switcher).
    public var shortcutHandler: ((NSEvent) -> Bool)?
    public var writeHandler: (@Sendable (Data) -> Void)?
    public private(set) var title = ""
    /// Called when the view takes keyboard focus (a click, or the app moving focus to it).
    public var onFocus: (() -> Void)?
    /// The block this view mirrors right now. Read from any thread (the write callback), so locked.
    public var paneID: String? {
        get { paneLock.lock(); defer { paneLock.unlock() }; return _paneID }
        set { paneLock.lock(); _paneID = newValue; paneLock.unlock() }
    }
    private let paneLock = NSLock()
    private var _paneID: String?
    public var onTitleChange: ((String) -> Void)?
    /// A ⌘-clicked link (URL or file path). Return true when handled; otherwise it opens on this Mac.
    public var onOpenLink: ((String) -> Bool)?
    /// Find in scrollback (libghostty's search): match count and the selected match, nil when unknown.
    public var onSearchTotal: ((Int?) -> Void)?
    public var onSearchSelected: ((Int?) -> Void)?
    /// Files dropped on the view. Return true when handled (a remote pane uploads them); otherwise
    /// their paths are pasted, shell-escaped, as for a drop on a local terminal.
    public var onDropFiles: (([URL]) -> Bool)?

    private var surface: ghostty_surface_t?
    private var markedText = NSMutableAttributedString()
    private var keyTextAccumulator: [String]?
    private var trackingArea: NSTrackingArea?

    // Output-queue state (touched only from the serial stream thread).
    private var snapshotBuffer = Data()
    private var gridGeneration: UInt64 = 0
    private var lastProposed: (Int, Int, Int, Int)?

    public override var acceptsFirstResponder: Bool { true }
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    public override var isOpaque: Bool { true }

    // MARK: Lifecycle

    public override init(frame: NSRect) { super.init(frame: frame) }

    /// Creates the libghostty surface; false if the runtime is not started or libghostty refuses.
    @MainActor
    public func createSurface() -> Bool {
        guard surface == nil, let app = GhosttyRuntime.shared.app else { return surface != nil }
        wantsLayer = true
        registerForDraggedTypes([.fileURL, .string])
        NotificationCenter.default.addObserver(self, selector: #selector(screenChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        var options = ghostty_surface_config_new()
        options.platform_tag = GHOSTTY_PLATFORM_MACOS
        options.platform.macos.nsview = Unmanaged.passUnretained(self).toOpaque()
        options.userdata = Unmanaged.passUnretained(self).toOpaque()
        options.scale_factor = Double(NSScreen.main?.backingScaleFactor ?? 2)
        options.io_mode = GHOSTTY_SURFACE_IO_MANUAL_MIRROR
        options.io_write_cb = { userdata, bytes, count in
            guard let userdata, count > 0 else { return }
            let view = Unmanaged<TerminalView>.fromOpaque(userdata).takeUnretainedValue()
            view.writeHandler?(Data(bytes: bytes, count: Int(count)))
        }
        options.io_write_userdata = Unmanaged.passUnretained(self).toOpaque()
        guard let surface = ghostty_surface_new(app, &options) else { return false }
        self.surface = surface
        GhosttyRuntime.shared.register(self)
        ghostty_surface_set_host_sized(surface, true)
        ghostty_surface_set_reflow_preview(surface, true)
        ghostty_surface_set_occlusion(surface, false)
        return true
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    @MainActor
    func apply(config: ghostty_config_t, dark: Bool) {
        guard let surface else { return }
        ghostty_surface_update_config(surface, config)
        ghostty_surface_set_color_scheme(surface, dark ? GHOSTTY_COLOR_SCHEME_DARK : GHOSTTY_COLOR_SCHEME_LIGHT)
    }

    // The surface lives as long as the process; freeing it would have to be ordered against the
    // stream thread (see ghostty_io_write_cb notes), which is not worth it for a long-lived panel.

    // MARK: Visibility

    /// Hidden panels must not render (N8).
    public func setVisible(_ visible: Bool) {
        guard let surface else { return }
        ghostty_surface_set_occlusion(surface, visible)
        if visible { updateSize() }
    }

    // MARK: Output queue (serial, not the main thread)

    /// Call before the first feed of every (re)opened stream.
    public func beginStream() {
        snapshotBuffer.removeAll(keepingCapacity: true)
    }

    public func feed(_ feed: TerminalFeed) {
        guard let surface else { return }
        switch feed {
        case .snapshot(let data):
            snapshotBuffer.append(data)
        case .snapshotEnd:
            let buffer = snapshotBuffer
            snapshotBuffer = Data()
            let ok = buffer.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
                return ghostty_surface_restore_snapshot(surface, base, raw.count, GHOSTTY_SURFACE_SNAPSHOT_COMPLETE)
            }
            if ok {
                // Lock the grid to the server's: the view may be bigger or smaller until the
                // server answers our resize request.
                let grid = ghostty_surface_grid(surface)
                gridGeneration += 1
                _ = ghostty_surface_set_grid(surface, grid.columns, grid.rows, gridGeneration)
            }
            DispatchQueue.main.async { [weak self] in self?.updateSize(force: true) }
        case .output(let data):
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return }
                ghostty_surface_process_output(surface, base, UInt(raw.count))
            }
        case .message(let data):
            // {"type":"resize","cols":N,"rows":M,...} arrives in byte order with the output.
            guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  object["type"] as? String == "resize",
                  let cols = object["cols"] as? Int, let rows = object["rows"] as? Int,
                  cols > 0, rows > 0, cols <= 0xFFFF, rows <= 0xFFFF else { return }
            gridGeneration += 1
            _ = ghostty_surface_set_grid(surface, UInt16(cols), UInt16(rows), gridGeneration)
        }
    }

    // MARK: Size and scale

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateSize()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        // The layer's contentsScale must follow the window's: libghostty renders at the backing
        // resolution itself, and a stale contentsScale (after a display or resolution change) makes
        // Core Animation shrink or blow up the whole picture (Ghostty's macOS app does the same).
        if let window {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.contentsScale = window.backingScaleFactor
            CATransaction.commit()
        }
        guard let surface else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        ghostty_surface_set_content_scale(surface, scale, scale)
        updateSize(force: true)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeScreenNotification, object: nil)
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(screenChanged),
                                                   name: NSWindow.didChangeScreenNotification, object: window)
        }
        screenChanged()
    }

    /// A move to another display, or that display's resolution or scaling changed: tell libghostty
    /// the display (for its vsync) and apply the scale again.
    @objc private func screenChanged() {
        if let surface, let number = window?.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            ghostty_surface_set_display_id(surface, number.uint32Value)
        }
        viewDidChangeBackingProperties()
    }

    private func updateSize(force: Bool = false) {
        guard let surface, bounds.width > 0, bounds.height > 0 else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        ghostty_surface_set_size(surface, UInt32(bounds.width * scale), UInt32(bounds.height * scale))
        let size = ghostty_surface_size(surface)
        guard size.columns > 0, size.rows > 0 else { return }
        let key = (Int(size.columns), Int(size.rows), Int(size.cell_width_px), Int(size.cell_height_px))
        if !force, let last = lastProposed, last == key { return }
        lastProposed = key
        delegate?.terminalView(self, proposedColumns: key.0, rows: key.1, cellWidth: key.2, cellHeight: key.3)
    }

    // MARK: Focus

    public override func becomeFirstResponder() -> Bool {
        if let surface { ghostty_surface_set_focus(surface, true) }
        let ok = super.becomeFirstResponder()
        if ok { onFocus?() }
        return ok
    }

    public override func resignFirstResponder() -> Bool {
        if let surface { ghostty_surface_set_focus(surface, false) }
        return super.resignFirstResponder()
    }

    public func setWindowFocused(_ focused: Bool) {
        guard let surface else { return }
        ghostty_surface_set_focus(surface, focused)
    }

    // MARK: Keyboard

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, window?.firstResponder === self else { return false }
        if shortcutHandler?(event) == true { return true }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, let key = event.charactersIgnoringModifiers?.lowercased() {
            switch key {
            case "c": copySelection(); return true
            case "v": paste(); return true
            case "a": selectAll(); return true
            default: break
            }
        }
        return false
    }

    public func copySelection() {
        guard let surface, ghostty_surface_has_selection(surface) else { return }
        var text = ghostty_text_s()
        guard ghostty_surface_read_selection(surface, &text), let bytes = text.text else { return }
        let string = String(decoding: UnsafeBufferPointer(start: UnsafeRawPointer(bytes).assumingMemoryBound(to: UInt8.self),
                                                          count: Int(text.text_len)), as: UTF8.self)
        ghostty_surface_free_text(surface, &text)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }

    /// How many times ⌘V reached paste(); for the --paste-test developer flag only.
    public nonisolated(unsafe) static var debugPasteCount = 0

    /// ⌘V: files copied in Finder go in as a drop would (paths typed; a remote pane gets them uploaded),
    /// text is pasted, and a picture alone on the clipboard (a screenshot) is saved as a PNG and dropped.
    public func paste() {
        Self.debugPasteCount += 1
        guard surface != nil else { return }
        let board = NSPasteboard.general
        let files = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !files.isEmpty { drop(files); return }
        if let string = board.string(forType: .string), !string.isEmpty { paste(text: string); return }
        if let image = Self.savePastedImage(from: board) { drop([image]) }
    }

    /// The clipboard's picture as a PNG in a private folder of the user's temporary directory; files there
    /// older than a day are removed first.
    static func savePastedImage(from board: NSPasteboard) -> URL? {
        let png: Data
        if let data = board.data(forType: .png) {
            png = data
        } else if let tiff = board.data(forType: .tiff), let rep = NSBitmapImageRep(data: tiff),
                  let data = rep.representation(using: .png, properties: [:]) {
            png = data
        } else {
            return nil
        }
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("rexfloat-pasted", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let dayAgo = Date().addingTimeInterval(-86_400)
        for file in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if (modified ?? .distantPast) < dayAgo { try? fm.removeItem(at: file) }
        }
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        let name = "pasted-\(stamp.string(from: Date()))-\(UUID().uuidString.prefix(4).lowercased()).png"
        let url = dir.appendingPathComponent(name)
        guard fm.createFile(atPath: url.path, contents: png, attributes: [.posixPermissions: 0o600]) else { return nil }
        return url
    }

    private func paste(text string: String) {
        guard let surface, !string.isEmpty else { return }
        string.withCString { ghostty_surface_paste_text(surface, $0, UInt(strlen($0))) }
    }

    // MARK: Drag and drop

    private static func droppedFiles(_ info: NSDraggingInfo) -> [URL] {
        let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                       options: [.urlReadingFileURLsOnly: true]) as? [URL]
        return urls ?? []
    }

    public override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard surface != nil else { return [] }
        if !Self.droppedFiles(sender).isEmpty { return .copy }
        return sender.draggingPasteboard.string(forType: .string) != nil ? .copy : []
    }

    public override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { draggingEntered(sender) }

    public override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard surface != nil else { return false }
        window?.makeFirstResponder(self)
        let files = Self.droppedFiles(sender)
        if !files.isEmpty { drop(files); return true }
        guard let text = sender.draggingPasteboard.string(forType: .string) else { return false }
        paste(text: text)
        return true
    }

    /// What a drop of files does: `onDropFiles` (a remote pane uploads them), else paste their paths.
    public func drop(_ files: [URL]) {
        if onDropFiles?(files) == true { return }
        paste(text: files.map { Self.shellEscaped($0.path) }.joined(separator: " "))
    }

    /// A path as one shell word: backslashes before the characters a shell would read specially
    /// (the same set Ghostty escapes for a drop).
    public static func shellEscaped(_ path: String) -> String {
        let special = Set("\\ ()[]{}<>\"'`!#$&;|*?\t")
        var out = ""
        for ch in path {
            if special.contains(ch) { out.append("\\") }
            out.append(ch)
        }
        return out
    }

    /// Searches the screen and scrollback for `needle`; an empty needle clears the highlights.
    public func search(_ needle: String) {
        _ = perform(binding: needle.isEmpty ? "end_search" : "search:" + needle)
    }

    public func searchNext(_ forward: Bool) {
        _ = perform(binding: forward ? "navigate_search:next" : "navigate_search:previous")
    }

    public func endSearch() { _ = perform(binding: "end_search") }

    /// The selected text, for seeding the search field.
    public func selectedText() -> String? {
        guard let surface, ghostty_surface_has_selection(surface) else { return nil }
        var text = ghostty_text_s()
        guard ghostty_surface_read_selection(surface, &text), let bytes = text.text else { return nil }
        defer { ghostty_surface_free_text(surface, &text) }
        return String(decoding: UnsafeBufferPointer(start: UnsafeRawPointer(bytes).assumingMemoryBound(to: UInt8.self),
                                                    count: Int(text.text_len)), as: UTF8.self)
    }

    private func perform(binding action: String) -> Bool {
        guard let surface else { return false }
        return action.withCString { ghostty_surface_binding_action(surface, $0, UInt(strlen($0))) }
    }

    private func selectAll() {
        guard let surface else { return }
        "select_all".withCString { _ = ghostty_surface_binding_action(surface, $0, UInt(strlen($0))) }
    }

    public override func keyDown(with event: NSEvent) {
        guard let surface else { super.keyDown(with: event); return }
        let action = event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS

        // Let libghostty decide which modifiers take part in text translation (Option as Alt).
        let translatedMods = ghostty_surface_key_translation_mods(surface, Self.ghosttyMods(event.modifierFlags))
        var translationFlags = event.modifierFlags
        for (flag, bit) in [(NSEvent.ModifierFlags.shift, GHOSTTY_MODS_SHIFT), (.control, GHOSTTY_MODS_CTRL),
                            (.option, GHOSTTY_MODS_ALT), (.command, GHOSTTY_MODS_SUPER)] {
            if translatedMods.rawValue & bit.rawValue != 0 { translationFlags.insert(flag) } else { translationFlags.remove(flag) }
        }
        let translationEvent: NSEvent
        if translationFlags == event.modifierFlags {
            translationEvent = event
        } else {
            translationEvent = NSEvent.keyEvent(
                with: event.type, location: event.locationInWindow, modifierFlags: translationFlags,
                timestamp: event.timestamp, windowNumber: event.windowNumber, context: nil,
                characters: event.characters(byApplyingModifiers: translationFlags) ?? "",
                charactersIgnoringModifiers: event.charactersIgnoringModifiers ?? "",
                isARepeat: event.isARepeat, keyCode: event.keyCode) ?? event
        }

        keyTextAccumulator = []
        defer { keyTextAccumulator = nil }
        let markedBefore = markedText.length > 0
        interpretKeyEvents([translationEvent])
        syncPreedit(clearIfNeeded: markedBefore)

        if let list = keyTextAccumulator, !list.isEmpty {
            for text in list { sendKey(action, event: event, translation: translationEvent, text: text, composing: false) }
        } else {
            sendKey(action, event: event, translation: translationEvent,
                    text: Self.ghosttyCharacters(translationEvent), composing: markedText.length > 0 || markedBefore)
        }
    }

    public override func keyUp(with event: NSEvent) {
        sendKey(GHOSTTY_ACTION_RELEASE, event: event, translation: event, text: nil, composing: false)
    }

    public override func flagsChanged(with event: NSEvent) {
        let mask: UInt32
        switch event.keyCode {
        case 0x39: mask = GHOSTTY_MODS_CAPS.rawValue
        case 0x38, 0x3C: mask = GHOSTTY_MODS_SHIFT.rawValue
        case 0x3B, 0x3E: mask = GHOSTTY_MODS_CTRL.rawValue
        case 0x3A, 0x3D: mask = GHOSTTY_MODS_ALT.rawValue
        case 0x37, 0x36: mask = GHOSTTY_MODS_SUPER.rawValue
        default: return
        }
        let mods = Self.ghosttyMods(event.modifierFlags)
        var action = GHOSTTY_ACTION_RELEASE
        if mods.rawValue & mask != 0 {
            // The pressed side matters: a key of the other side may still be held.
            let sidePressed: Bool
            switch event.keyCode {
            case 0x38: sidePressed = event.modifierFlags.rawValue & UInt(NX_DEVICELSHIFTKEYMASK) != 0
            case 0x3C: sidePressed = event.modifierFlags.rawValue & UInt(NX_DEVICERSHIFTKEYMASK) != 0
            case 0x3B: sidePressed = event.modifierFlags.rawValue & UInt(NX_DEVICELCTLKEYMASK) != 0
            case 0x3E: sidePressed = event.modifierFlags.rawValue & UInt(NX_DEVICERCTLKEYMASK) != 0
            case 0x3A: sidePressed = event.modifierFlags.rawValue & UInt(NX_DEVICELALTKEYMASK) != 0
            case 0x3D: sidePressed = event.modifierFlags.rawValue & UInt(NX_DEVICERALTKEYMASK) != 0
            case 0x37: sidePressed = event.modifierFlags.rawValue & UInt(NX_DEVICELCMDKEYMASK) != 0
            case 0x36: sidePressed = event.modifierFlags.rawValue & UInt(NX_DEVICERCMDKEYMASK) != 0
            default: sidePressed = true
            }
            if sidePressed { action = GHOSTTY_ACTION_PRESS }
        }
        sendKey(action, event: event, translation: event, text: nil, composing: false)
        // ⌘ pressed or released over a link: refresh the hover (pointer cursor, underline) without a mouse move.
        if mask == GHOSTTY_MODS_SUPER.rawValue, let surface, let window {
            let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            if bounds.contains(point) { ghostty_surface_mouse_pos(surface, point.x, frame.height - point.y, mouseMods(event.modifierFlags)) }
        }
    }

    private func sendKey(_ action: ghostty_input_action_e, event: NSEvent, translation: NSEvent,
                         text: String?, composing: Bool) {
        guard let surface else { return }
        var key = ghostty_input_key_s()
        key.action = action
        key.keycode = UInt32(event.keyCode)
        key.mods = Self.ghosttyMods(event.modifierFlags)
        key.consumed_mods = Self.ghosttyMods(translation.modifierFlags.subtracting([.control, .command]))
        key.composing = composing
        key.unshifted_codepoint = 0
        if event.type == .keyDown || event.type == .keyUp,
           let chars = event.characters(byApplyingModifiers: []), let scalar = chars.unicodeScalars.first {
            key.unshifted_codepoint = scalar.value
        }
        if let text, let first = text.utf8.first, first >= 0x20 {
            text.withCString { pointer in
                key.text = pointer
                _ = ghostty_surface_key(surface, key)
            }
        } else {
            key.text = nil
            _ = ghostty_surface_key(surface, key)
        }
    }

    static func ghosttyCharacters(_ event: NSEvent) -> String? {
        guard let characters = event.characters, !characters.isEmpty else { return nil }
        if characters.unicodeScalars.count == 1, let scalar = characters.unicodeScalars.first {
            // Control characters are encoded by libghostty from the key itself.
            if scalar.value < 0x20 {
                return event.characters(byApplyingModifiers: event.modifierFlags.subtracting(.control))
            }
            // Function keys live in the private use area.
            if scalar.value >= 0xF700 && scalar.value <= 0xF8FF { return nil }
        }
        return characters
    }

    static func ghosttyMods(_ flags: NSEvent.ModifierFlags) -> ghostty_input_mods_e {
        var raw: UInt32 = 0
        if flags.contains(.shift) { raw |= GHOSTTY_MODS_SHIFT.rawValue }
        if flags.contains(.control) { raw |= GHOSTTY_MODS_CTRL.rawValue }
        if flags.contains(.option) { raw |= GHOSTTY_MODS_ALT.rawValue }
        if flags.contains(.command) { raw |= GHOSTTY_MODS_SUPER.rawValue }
        if flags.contains(.capsLock) { raw |= GHOSTTY_MODS_CAPS.rawValue }
        if flags.contains(.numericPad) { raw |= GHOSTTY_MODS_NUM.rawValue }
        let device = flags.rawValue
        if device & UInt(NX_DEVICERSHIFTKEYMASK) != 0 { raw |= GHOSTTY_MODS_SHIFT_RIGHT.rawValue }
        if device & UInt(NX_DEVICERCTLKEYMASK) != 0 { raw |= GHOSTTY_MODS_CTRL_RIGHT.rawValue }
        if device & UInt(NX_DEVICERALTKEYMASK) != 0 { raw |= GHOSTTY_MODS_ALT_RIGHT.rawValue }
        if device & UInt(NX_DEVICERCMDKEYMASK) != 0 { raw |= GHOSTTY_MODS_SUPER_RIGHT.rawValue }
        return ghostty_input_mods_e(rawValue: raw)
    }

    // MARK: Mouse

    public override func updateTrackingAreas() {
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .inVisibleRect, .activeAlways],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
        super.updateTrackingAreas()
    }

    /// ⌘ is the link modifier. Programs that capture the mouse (vim, TUIs) would get the click instead, so with ⌘
    /// held over such a program the pointer also carries Shift, which makes libghostty bypass mouse reporting.
    func mouseMods(_ flags: NSEvent.ModifierFlags) -> ghostty_input_mods_e {
        guard flags.contains(.command), let surface, ghostty_surface_mouse_captured(surface) else { return Self.ghosttyMods(flags) }
        return Self.ghosttyMods(flags.union(.shift))
    }

    private func sendPosition(_ event: NSEvent) {
        guard let surface else { return }
        let point = convert(event.locationInWindow, from: nil)
        ghostty_surface_mouse_pos(surface, point.x, frame.height - point.y, mouseMods(event.modifierFlags))
    }

    private func sendButton(_ state: ghostty_input_mouse_state_e, _ button: ghostty_input_mouse_button_e, _ event: NSEvent) {
        guard let surface else { return }
        sendPosition(event)
        // libghostty finds the link under the pointer when it processes the position; a ⌘-click that
        // arrives without a prior move (non-key panel, no hover) must let it do that before the press.
        if event.modifierFlags.contains(.command) { GhosttyRuntime.shared.tick() }
        _ = ghostty_surface_mouse_button(surface, state, button, mouseMods(event.modifierFlags))
    }

    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        sendButton(GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT, event)
    }
    public override func mouseUp(with event: NSEvent) { sendButton(GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT, event) }
    public override func rightMouseDown(with event: NSEvent) { sendButton(GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_RIGHT, event) }
    public override func rightMouseUp(with event: NSEvent) { sendButton(GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_RIGHT, event) }
    public override func otherMouseDown(with event: NSEvent) { sendButton(GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_MIDDLE, event) }
    public override func otherMouseUp(with event: NSEvent) { sendButton(GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_MIDDLE, event) }
    public override func mouseMoved(with event: NSEvent) { sendPosition(event) }
    public override func mouseDragged(with event: NSEvent) { sendPosition(event) }
    public override func rightMouseDragged(with event: NSEvent) { sendPosition(event) }
    public override func otherMouseDragged(with event: NSEvent) { sendPosition(event) }
    public override func mouseExited(with event: NSEvent) {
        guard let surface else { return }
        ghostty_surface_mouse_pos(surface, -1, -1, Self.ghosttyMods(event.modifierFlags))
    }

    public override func scrollWheel(with event: NSEvent) {
        guard let surface else { return }
        var x = event.scrollingDeltaX, y = event.scrollingDeltaY
        let precise = event.hasPreciseScrollingDeltas
        if precise { x *= 2; y *= 2 }
        var mods: Int32 = precise ? 1 : 0
        let momentum: Int32
        switch event.momentumPhase {
        case .began: momentum = 1
        case .stationary: momentum = 2
        case .changed: momentum = 3
        case .ended: momentum = 4
        case .cancelled: momentum = 5
        case .mayBegin: momentum = 6
        default: momentum = 0
        }
        mods |= momentum << 1
        ghostty_surface_mouse_scroll(surface, x, y, mods)
    }

    // MARK: Actions from libghostty (main thread)

    func handle(action: ghostty_action_s) -> Bool {
        switch action.tag {
        case GHOSTTY_ACTION_SET_TITLE:
            title = String(cString: action.action.set_title.title)
            onTitleChange?(title)
            return true
        case GHOSTTY_ACTION_OPEN_URL:
            let open = action.action.open_url
            let raw = open.url
            let text = String(decoding: UnsafeBufferPointer(start: UnsafeRawPointer(raw).assumingMemoryBound(to: UInt8.self),
                                                            count: Int(open.len)), as: UTF8.self)
            if onOpenLink?(text) == true { return true }
            let url = URL(string: text) ?? URL(fileURLWithPath: (text as NSString).expandingTildeInPath)
            if ProcessInfo.processInfo.environment["REXFLOAT_DEBUG_NOOPEN"] == "1" {
                print("debug: open_url action, kind", open.kind.rawValue)  // never the URL itself
                return true
            }
            NSWorkspace.shared.open(url)
            return true
        case GHOSTTY_ACTION_MOUSE_SHAPE:
            switch action.action.mouse_shape {
            case GHOSTTY_MOUSE_SHAPE_POINTER: NSCursor.pointingHand.set()
            case GHOSTTY_MOUSE_SHAPE_TEXT: NSCursor.iBeam.set()
            case GHOSTTY_MOUSE_SHAPE_CROSSHAIR: NSCursor.crosshair.set()
            default: NSCursor.arrow.set()
            }
            return true
        case GHOSTTY_ACTION_RING_BELL:
            NSSound.beep()
            return true
        case GHOSTTY_ACTION_SEARCH_TOTAL:
            let total = action.action.search_total.total
            DispatchQueue.main.async { [weak self] in self?.onSearchTotal?(total < 0 ? nil : Int(total)) }
            return true
        case GHOSTTY_ACTION_SEARCH_SELECTED:
            let selected = action.action.search_selected.selected
            DispatchQueue.main.async { [weak self] in self?.onSearchSelected?(selected < 0 ? nil : Int(selected)) }
            return true
        case GHOSTTY_ACTION_START_SEARCH, GHOSTTY_ACTION_END_SEARCH:
            return true
        case GHOSTTY_ACTION_RENDER, GHOSTTY_ACTION_CELL_SIZE, GHOSTTY_ACTION_SCROLLBAR, GHOSTTY_ACTION_RENDERER_HEALTH,
             GHOSTTY_ACTION_COLOR_CHANGE, GHOSTTY_ACTION_MOUSE_OVER_LINK, GHOSTTY_ACTION_SELECTION_CHANGED:
            return true
        default:
            return false
        }
    }

    // MARK: NSTextInputClient

    private func syncPreedit(clearIfNeeded: Bool = true) {
        guard let surface else { return }
        if markedText.length > 0 {
            markedText.string.withCString { ghostty_surface_preedit(surface, $0, UInt(strlen($0))) }
        } else if clearIfNeeded {
            ghostty_surface_preedit(surface, nil, 0)
        }
    }

    public func hasMarkedText() -> Bool { markedText.length > 0 }
    public func markedRange() -> NSRange {
        markedText.length > 0 ? NSRange(location: 0, length: markedText.length) : NSRange(location: NSNotFound, length: 0)
    }
    public func selectedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }

    public func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        switch string {
        case let attributed as NSAttributedString: markedText = NSMutableAttributedString(attributedString: attributed)
        case let plain as String: markedText = NSMutableAttributedString(string: plain)
        default: return
        }
        // Outside of a key event (a palette or an on-screen keyboard) there is no keyDown to sync.
        if keyTextAccumulator == nil { syncPreedit() }
    }

    public func unmarkText() {
        if markedText.length > 0 { markedText.mutableString.setString(""); syncPreedit() }
    }

    public func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    public func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    public func characterIndex(for point: NSPoint) -> Int { 0 }

    public func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let surface else { return .zero }
        var x = 0.0, y = 0.0, w = 0.0, h = 0.0
        ghostty_surface_ime_point(surface, &x, &y, &w, &h)
        let viewRect = NSRect(x: x, y: frame.size.height - y, width: w, height: max(h, 0))
        guard let window else { return viewRect }
        return window.convertToScreen(convert(viewRect, to: nil))
    }

    public func insertText(_ string: Any, replacementRange: NSRange) {
        let text: String
        switch string {
        case let attributed as NSAttributedString: text = attributed.string
        case let plain as String: text = plain
        default: return
        }
        unmarkText()
        if keyTextAccumulator != nil {
            keyTextAccumulator?.append(text)
        } else if let surface, !text.isEmpty {
            text.withCString { ghostty_surface_text_input(surface, $0, UInt(strlen($0))) }
        }
    }

    public override func doCommand(by selector: Selector) {
        // Commands such as moveLeft: are encoded by libghostty from the key event itself.
    }
}
