import AppKit
import Foundation

/// Font, theme and margins "as in Rex" (F15). Rex keeps its settings in the `com.superlogical.rex`
/// preference domain (`Workspace.*` keys, read-only here, N5) and its themes in
/// `Rex.app/.../themes.json`. A key that is not stored means Rex uses its own default, so Rex Float
/// falls back to libghostty's defaults and lets `config.json` override single values.
public struct AppearanceOverrides: Sendable {
    public var fontFamily: String?
    public var fontSize: Double?
    public var paddingX: Double?
    public var paddingY: Double?
    public var themeID: String?
    public var optionAsAlt: String?
    public var rexAppPath: String?
    public init() {}
}

public enum RexAppearance {
    static let domain = "com.superlogical.rex" as CFString

    static func preference(_ key: String) -> Any? {
        CFPreferencesCopyAppValue(key as CFString, domain)
    }

    /// Ghostty configuration text for the current system appearance.
    public static func configText(dark: Bool, overrides: AppearanceOverrides = .init()) -> String {
        var lines: [String] = []
        let themeKey = dark ? "Workspace.darkThemeID" : "Workspace.lightThemeID"
        let themeID = overrides.themeID ?? (preference(themeKey) as? String)
            ?? (dark ? "whitby-bay" : "merino-light")
        if let theme = theme(id: themeID, rexAppPath: overrides.rexAppPath) {
            lines += themeLines(theme)
        }

        let family = overrides.fontFamily ?? (preference("Workspace.terminalFontName") as? String)
        if let family, !family.isEmpty { lines.append("font-family = \"\(family)\"") }
        let size = overrides.fontSize ?? (preference("Workspace.terminalFontPointSize") as? NSNumber)?.doubleValue
        if let size, size > 0 { lines.append("font-size = \(size)") }
        if let x = overrides.paddingX ?? (preference("Workspace.terminalPaddingX") as? NSNumber)?.doubleValue {
            lines.append("window-padding-x = \(Int(x))")
        }
        if let y = overrides.paddingY ?? (preference("Workspace.terminalPaddingY") as? NSNumber)?.doubleValue {
            lines.append("window-padding-y = \(Int(y))")
        }
        let option = overrides.optionAsAlt ?? (preference("Workspace.terminalOptionKeyBehavior") as? String)
        lines.append("macos-option-as-alt = \(mapOption(option))")
        if let blink = (preference("Workspace.terminalCursorStyle") as? String)?.lowercased(),
           ["block", "bar", "underline"].contains(blink) {
            lines.append("cursor-style = \(blink)")
        }
        if let copy = (preference("Workspace.terminalCopyOnSelect") as? NSNumber)?.boolValue, copy {
            lines.append("copy-on-select = clipboard")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Rex stores a single behaviour string; unknown values keep Option as the compose key,
    /// which is what makes right-Option Polish letters work.
    static func mapOption(_ raw: String?) -> String {
        guard let value = raw?.lowercased() else { return "false" }
        if value.contains("left") { return "left" }
        if value.contains("right") { return "right" }
        if value == "alt" || value == "true" || value.contains("both") || value.contains("meta") { return "true" }
        return "false"
    }

    /// The theme's `source` colors (hex strings: background, foreground, cursor, ansi[16]) for the chrome.
    public static func themeSource(dark: Bool, overrides: AppearanceOverrides = .init()) -> [String: Any]? {
        let key = dark ? "Workspace.darkThemeID" : "Workspace.lightThemeID"
        let id = overrides.themeID ?? (preference(key) as? String) ?? (dark ? "whitby-bay" : "merino-light")
        return theme(id: id, rexAppPath: overrides.rexAppPath)?["source"] as? [String: Any]
    }

    static func theme(id: String, rexAppPath: String?) -> [String: Any]? {
        let candidates = [rexAppPath, "/Applications/Rex.app", NSHomeDirectory() + "/Applications/Rex.app"].compactMap { $0 }
        for app in candidates {
            let path = app + "/Contents/Resources/SuperUI_SuperDesignTokens.bundle/Contents/Resources/themes.json"
            guard let data = FileManager.default.contents(atPath: path),
                  let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { continue }
            if let match = list.first(where: { $0["id"] as? String == id }) { return match }
        }
        return nil
    }

    static func themeLines(_ theme: [String: Any]) -> [String] {
        guard let source = theme["source"] as? [String: Any] else { return [] }
        var lines: [String] = []
        func color(_ key: String, _ name: String) {
            if let value = source[key] as? String, value.hasPrefix("#") { lines.append("\(name) = \(value)") }
        }
        color("background", "background")
        color("foreground", "foreground")
        color("cursor", "cursor-color")
        color("cursorText", "cursor-text")
        color("selectionBackground", "selection-background")
        color("selectionForeground", "selection-foreground")
        if let ansi = source["ansi"] as? [String] {
            for (index, value) in ansi.enumerated() where value.hasPrefix("#") && index < 16 {
                lines.append("palette = \(index)=\(value)")
            }
        }
        if source["paletteGenerate"] as? Bool == true { lines.append("palette-generate = true") }
        if source["paletteHarmonious"] as? Bool == true { lines.append("palette-harmonious = true") }
        return lines
    }
}
