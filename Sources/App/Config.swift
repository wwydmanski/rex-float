import FloatPanel
import Foundation

/// `~/.config/rexfloat/config.json`. Every field is optional; the file is never written by the app.
struct Config: Decodable {
    var hotkey: String?
    var edge: PanelEdge?
    var widthPercent: Double?
    var heightPercent: Double?
    var screen: PanelScreen?
    var animation: Bool?
    var hideOnFocusLoss: Bool?
    var hideFromSharing: Bool?
    var session: String?
    var socket: String?
    /// How many sessions stay connected in the background for instant switching (default 4).
    var sessionCache: Int?
    var fontFamily: String?
    var fontSize: Double?
    var paddingX: Double?
    var paddingY: Double?
    var theme: String?
    var optionAsAlt: String?
    var rexApp: String?

    static var url: URL {
        if let override = ProcessInfo.processInfo.environment["REXFLOAT_CONFIG"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        return URL(fileURLWithPath: NSHomeDirectory()).appending(path: ".config/rexfloat/config.json")
    }

    /// Returns the parsed config, or defaults plus a warning when the file is unreadable.
    static func load() -> (config: Config, warning: String?) {
        guard let data = FileManager.default.contents(atPath: url.path) else {
            return (Config(), nil)
        }
        do {
            return (try JSONDecoder().decode(Config.self, from: data), nil)
        } catch {
            return (Config(), "config.json is invalid; using defaults")
        }
    }

    var layout: PanelLayout {
        var layout = PanelLayout()
        if let edge { layout.edge = edge }
        if let widthPercent { layout.widthPercent = widthPercent }
        if let heightPercent { layout.heightPercent = heightPercent }
        if let screen { layout.screen = screen }
        if let animation { layout.animate = animation }
        if let hideOnFocusLoss { layout.hideOnFocusLoss = hideOnFocusLoss }
        if let hideFromSharing { layout.hideFromSharing = hideFromSharing }
        return layout
    }
}
