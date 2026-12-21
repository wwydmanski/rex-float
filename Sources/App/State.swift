import AppKit
import RexModel

/// What Rex Float remembers: which session it showed last and on which host (IDs, never terminal content),
/// the panel's frame and the shortcut set in Settings.
/// `~/.config/rexfloat/state.json`, written by the app, never read by Rex.
enum State {
    struct Stored: Codable { var lastSessionID: String?; var lastHost: RemoteHost?; var panelFrame: [Double]?; var hotkey: String?; var hostOrder: [String]?; var autoUpdate: Bool?; var rexVersionsSeen: [String]?; var activitySounds: Bool? }

    private static var url: URL {
        if let override = ProcessInfo.processInfo.environment["REXFLOAT_STATE"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        return URL(fileURLWithPath: NSHomeDirectory()).appending(path: ".config/rexfloat/state.json")
    }

    static func load() -> Stored {
        guard let data = FileManager.default.contents(atPath: url.path),
              let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return Stored() }
        return stored
    }

    static func save(panelFrame: NSRect?) {
        var stored = load()
        stored.panelFrame = panelFrame.map { [$0.origin.x, $0.origin.y, $0.width, $0.height] }
        write(stored)
    }

    static func save(lastSessionID: String, host: RemoteHost?) {
        var stored = load()
        stored.lastSessionID = lastSessionID
        stored.lastHost = host
        write(stored)
    }

    /// The shortcut chosen in Settings (nil: config.json's, else the default).
    static func save(hotkey: String?) {
        var stored = load()
        stored.hotkey = hotkey
        write(stored)
    }

    /// The user's order of remote hosts (their IDs), from the switcher or Settings.
    static func save(hostOrder: [String]) {
        var stored = load()
        stored.hostOrder = hostOrder
        write(stored)
    }

    /// Whether to look for updates by itself (nil: yes).
    static func save(autoUpdate: Bool) {
        var stored = load()
        stored.autoUpdate = autoUpdate
        write(stored)
    }

    /// Whether a program finishing, waiting for the user or failing plays a sound (nil: yes).
    static func save(activitySounds: Bool) {
        var stored = load()
        stored.activitySounds = activitySounds
        write(stored)
    }

    /// Rex versions ("hostID@version") already warned about in the panel, so the notice shows once.
    static func save(rexVersionsSeen: [String]) {
        var stored = load()
        stored.rexVersionsSeen = rexVersionsSeen
        write(stored)
    }

    private static func write(_ stored: Stored) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(stored) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
