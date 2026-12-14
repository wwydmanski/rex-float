import AppKit
import GhosttyNextKit

/// The single libghostty app instance. Main thread only.
@MainActor
public final class GhosttyRuntime {
    public static let shared = GhosttyRuntime()
    public private(set) var app: ghostty_app_t?
    private var config: ghostty_config_t?
    public private(set) var configDiagnostics: [String] = []
    /// Every view that has a surface, to hand them a new config (weak: views come and go with panes).
    private let views = NSHashTable<TerminalView>.weakObjects()

    private init() {}

    /// Creates the app once. `configText` is Ghostty configuration (see `RexAppearance`).
    public func start(configText: String) -> Bool {
        if app != nil { return true }
        var argv: [UnsafeMutablePointer<CChar>?] = [strdup("rexfloat"), nil]
        defer { free(argv[0]) }
        guard ghostty_init(1, &argv) == GHOSTTY_SUCCESS else { return false }
        guard let config = ghostty_config_new() else { return false }
        configText.withCString { text in
            ghostty_config_load_string(config, text, UInt(strlen(text)), "rexfloat")
        }
        ghostty_config_finalize(config)
        for index in 0..<ghostty_config_diagnostics_count(config) {
            configDiagnostics.append(String(cString: ghostty_config_get_diagnostic(config, index).message))
        }
        self.config = config

        var runtime = ghostty_runtime_config_s(
            userdata: Unmanaged.passUnretained(self).toOpaque(),
            supports_selection_clipboard: false,
            wakeup_cb: { _ in
                DispatchQueue.main.async { MainActor.assumeIsolated { GhosttyRuntime.shared.tick() } }
            },
            action_cb: { _, target, action in
                guard target.tag == GHOSTTY_TARGET_SURFACE, let surface = target.target.surface,
                      let userdata = ghostty_surface_userdata(surface) else { return false }
                let view = Unmanaged<TerminalView>.fromOpaque(userdata).takeUnretainedValue()
                return view.handle(action: action)
            },
            read_clipboard_cb: { _, _, _, _, _, _ in GHOSTTY_CLIPBOARD_READ_UNAVAILABLE },
            confirm_read_clipboard_cb: { _, _, _, _ in },
            write_clipboard_cb: { _, _, content, count, _ in
                guard count > 0 else { return }
                let data = content.pointee.data
                let text = String(decoding: UnsafeBufferPointer(start: UnsafeRawPointer(data).assumingMemoryBound(to: UInt8.self),
                                                                count: content.pointee.len), as: UTF8.self)
                DispatchQueue.main.async {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
            },
            close_surface_cb: nil)
        guard let app = ghostty_app_new(&runtime, config) else { return false }
        self.app = app
        return true
    }

    func register(_ view: TerminalView) { views.add(view) }

    /// Applies new configuration text (another theme, after the system appearance changed) to the app and every
    /// terminal, without restarting. Colors cross-fade; scrollback and programs are untouched.
    public func update(configText: String, dark: Bool) {
        guard let app, let next = ghostty_config_new() else { return }
        configText.withCString { text in
            ghostty_config_load_string(next, text, UInt(strlen(text)), "rexfloat")
        }
        ghostty_config_finalize(next)
        ghostty_app_update_config(app, next)
        ghostty_app_set_color_scheme(app, dark ? GHOSTTY_COLOR_SCHEME_DARK : GHOSTTY_COLOR_SCHEME_LIGHT)
        for view in views.allObjects { view.apply(config: next, dark: dark) }
        ghostty_config_free(config)
        config = next
    }

    func tick() {
        if let app { ghostty_app_tick(app) }
    }

    public func setFocus(_ focused: Bool) {
        if let app { ghostty_app_set_focus(app, focused) }
    }
}
