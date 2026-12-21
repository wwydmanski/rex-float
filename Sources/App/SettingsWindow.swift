import AppKit
import Carbon

/// Shortcut text helpers on top of `ShortcutParser` ("cmd+shift+e" is the stored form).
enum ShortcutText {
    static let defaultSpec = "cmd+shift+e"

    /// The spec for a key press, or nil when it has no modifier or an unsupported key.
    static func spec(for event: NSEvent) -> String? {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var parts: [String] = []
        if flags.contains(.control) { parts.append("ctrl") }
        if flags.contains(.option) { parts.append("alt") }
        if flags.contains(.shift) { parts.append("shift") }
        if flags.contains(.command) { parts.append("cmd") }
        guard !parts.isEmpty,
              let key = ShortcutParser.keyCodes.first(where: { $0.value == Int(event.keyCode) })?.key else { return nil }
        return (parts + [key]).joined(separator: "+")
    }

    /// "cmd+shift+e" → "⇧⌘E" (macOS order: ⌃⌥⇧⌘).
    static func display(_ spec: String) -> String {
        let parts = spec.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        var symbols = ""
        if parts.contains(where: { ["ctrl", "control"].contains($0) }) { symbols += "⌃" }
        if parts.contains(where: { ["alt", "opt", "option"].contains($0) }) { symbols += "⌥" }
        if parts.contains("shift") { symbols += "⇧" }
        if parts.contains(where: { ["cmd", "command", "super"].contains($0) }) { symbols += "⌘" }
        let modifiers: Set<String> = ["ctrl", "control", "alt", "opt", "option", "shift", "cmd", "command", "super"]
        let key = parts.first { !modifiers.contains($0) } ?? ""
        let names = ["space": "Space", "return": "↩", "tab": "⇥", "escape": "⎋"]
        return symbols + (names[key] ?? key.uppercased())
    }
}

/// Rex Float's own settings (⌘, or Settings… in the menu bar menu): the shortcut that shows the panel,
/// and the remote hosts (order, names, addresses, adding and removing).
@MainActor
final class SettingsWindow: NSWindowController {
    /// Applies a spec; returns an error to show when the shortcut cannot be registered.
    var apply: ((String) -> String?)?
    /// Pauses the global shortcut while recording, so pressing the current one is recorded too.
    var setRecording: ((Bool) -> Void)?
    var current: () -> String = { ShortcutText.defaultSpec }
    var configOverridden: () -> Bool = { false }

    let hosts = HostsSettingsView()
    private let recorder = NSButton(title: "", target: nil, action: nil)
    private let message = NSTextField(labelWithString: "")
    private let autoUpdate = NSButton(checkboxWithTitle: "Check for updates automatically", target: nil, action: nil)
    private let sounds = NSButton(checkboxWithTitle: "Play a sound when a program finishes, needs you, or fails",
                                  target: nil, action: nil)
    private var monitor: Any?

    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 440),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Rex Float Settings"
        window.isReleasedWhenClosed = false
        // Not minimizable or zoomable: hide those two greyed buttons, keep close.
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        super.init(window: window)

        let label = NSTextField(labelWithString: "Show / hide panel:")
        recorder.bezelStyle = .rounded
        recorder.target = self
        recorder.action = #selector(startRecording)
        let reset = NSButton(title: "Reset", target: self, action: #selector(resetShortcut))
        reset.bezelStyle = .rounded
        message.textColor = .secondaryLabelColor
        message.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        message.lineBreakMode = .byWordWrapping
        message.maximumNumberOfLines = 2

        let row = NSStackView(views: [label, recorder, reset])
        row.spacing = 10
        recorder.widthAnchor.constraint(greaterThanOrEqualToConstant: 140).isActive = true
        autoUpdate.target = self
        autoUpdate.action = #selector(toggleAutoUpdate)
        let version = NSTextField(labelWithString: "Version \(Updates.shared.currentVersion)")
        version.textColor = .secondaryLabelColor
        let updates = NSStackView(views: [autoUpdate, version])
        updates.spacing = 16
        sounds.target = self
        sounds.action = #selector(toggleSounds)
        let line = NSBox()
        line.boxType = .separator
        let stack = NSStackView(views: [row, message, updates, sounds, line, hosts])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        window.contentView?.addSubview(stack)
        if let content = window.contentView {
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
                stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
                stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
                stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -20),
                message.widthAnchor.constraint(lessThanOrEqualToConstant: 480),
                line.widthAnchor.constraint(equalTo: stack.widthAnchor),
                hosts.widthAnchor.constraint(equalTo: stack.widthAnchor),
            ])
        }
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopRecording() }
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    func reloadHosts() { hosts.reload() }

    func present() {
        refresh(note: nil)
        hosts.reload()
        NSApp.activate(ignoringOtherApps: true)
        window?.center()
        window?.makeKeyAndOrderFront(nil)
    }

    private func refresh(note: String?) {
        recorder.title = ShortcutText.display(current())
        autoUpdate.state = Updates.automaticChecks ? .on : .off
        sounds.state = ActivitySounds.enabled ? .on : .off
        message.stringValue = note ?? (configOverridden()
            ? "Overrides the hotkey in ~/.config/rexfloat/config.json."
            : "Click the shortcut, then press a new one with ⌘, ⌥, ⌃ or ⇧. Esc cancels.")
    }

    @objc private func startRecording() {
        guard monitor == nil else { return }
        recorder.title = "Type shortcut…"
        message.stringValue = "Press the new shortcut. Esc cancels."
        setRecording?(true)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if event.keyCode == UInt16(kVK_Escape) {
                stopRecording(); refresh(note: nil); return nil
            }
            guard let spec = ShortcutText.spec(for: event) else {
                message.stringValue = "Use at least one of ⌘ ⌥ ⌃ ⇧ with a letter, digit, F-key or punctuation."
                return nil
            }
            stopRecording()
            refresh(note: apply?(spec))
            return nil
        }
    }

    private func stopRecording() {
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil; setRecording?(false) }
    }

    /// Off: no request leaves the app until "Check for Updates…" is chosen.
    @objc private func toggleAutoUpdate() {
        State.save(autoUpdate: autoUpdate.state == .on)
        Updates.shared.start()
    }

    @objc private func toggleSounds() {
        State.save(activitySounds: sounds.state == .on)
        if sounds.state == .on { ActivitySounds.shared.play(.done) }
    }

    @objc private func resetShortcut() {
        stopRecording()
        refresh(note: apply?(ShortcutText.defaultSpec))
    }
}
