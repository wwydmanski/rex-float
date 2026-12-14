import Foundation

/// What a tab says its programs are doing (Program Status Protocol, OSC 7501), most urgent first.
public enum Activity: Int, Comparable, Sendable {
    case idle = 0, done, working, error, blocked
    public static func < (a: Activity, b: Activity) -> Bool { a.rawValue < b.rawValue }

    init(state: String) {
        switch state {
        case "working": self = .working
        case "done": self = .done
        case "error": self = .error
        case "blocked": self = .blocked
        default: self = .idle
        }
    }
}

public struct TabInfo: Equatable, Sendable {
    public let windowID: String
    /// Custom label, or the program's title, or the foreground process, or the server's default label.
    public let title: String
    /// The label the user set; nil while the server's default label ("Window 89abcdef") is in place.
    public let customLabel: String?
    public let isActive: Bool
    public let activity: Activity
    public let focusedBlockID: String?
    /// Foreground program (or shell) and working directory of the focused pane, for the pane header.
    public let program: String?
    public let directory: String?
}

/// A rectangle in fractions of the window, origin at the top left (as Rex sends it).
public struct UnitRect: Equatable, Sendable {
    public var x, y, w, h: Double
    public static let full = UnitRect(x: 0, y: 0, w: 1, h: 1)
    init(_ a: [Double]) { x = a[0]; y = a[1]; w = a[2]; h = a[3] }
    public init(x: Double, y: Double, w: Double, h: Double) { self.x = x; self.y = y; self.w = w; self.h = h }
}

/// One pane of the active tab, where to draw it and what its header says.
public struct PaneInfo: Equatable, Sendable {
    public let blockID: String
    public let rect: UnitRect
    public let isFocused: Bool
    public let isZoomed: Bool
    public let isFloating: Bool
    /// False for blocks that aren't terminals: drawn as an empty card.
    public let isTerminal: Bool
    /// The program's own title (e.g. Claude Code's), if it set one.
    public let title: String?
    public let program: String?
    public let directory: String?
    public let activity: Activity
}

public enum SplitAxis: Sendable { case horizontal, vertical }

/// A border between two panes that can be dragged.
public struct SplitInfo: Equatable, Sendable {
    public let splitID: String
    public let direction: SplitAxis
    /// The space the split divides.
    public let rect: UnitRect
    public let ratio: Double
    /// A block touching the border on each side (what `session.resize_pane` wants).
    public let beforeBlockID: String
    public let afterBlockID: String
}

/// Everything the chrome needs, derived from the server's view. Never edited locally.
public struct SessionViewModel: Equatable, Sendable {
    public var sessionID: String
    public var sessionLabel: String
    /// nil for the local Mac.
    public var hostLabel: String? = nil
    /// nil for the local Mac; matches `RemoteHost.id`.
    public var hostID: String? = nil
    public var tabs: [TabInfo]
    /// Panes of the active tab (tiled first, floating on top), and the borders between tiled panes.
    public var panes: [PaneInfo] = []
    public var splits: [SplitInfo] = []
    /// Panes of the other tabs, laid out in their own tab: kept streaming while hidden so a tab switch
    /// only shows them (on a remote host, opening streams anew took several round trips).
    public var background: [PaneInfo] = []
    public static let empty = SessionViewModel(sessionID: "", sessionLabel: "", hostLabel: nil, tabs: [])
}

enum ViewModelBuilder {
    static let shells: Set<String> = ["sh", "bash", "zsh", "fish", "dash", "ksh", "tcsh", "csh", "nu", "login"]

    /// The server names unlabeled windows "Window 89abcdef" (the first 8 hex digits of the ID).
    static func isDefaultLabel(_ label: String) -> Bool {
        guard label.hasPrefix("Window ") else { return false }
        let tail = label.dropFirst("Window ".count)
        return tail.count == 8 && tail.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    static func isShell(_ name: String?) -> Bool {
        guard let name else { return true }
        let base = name.split(separator: "/").last.map(String.init) ?? name
        return shells.contains(base.trimmingCharacters(in: CharacterSet(charactersIn: "-")).lowercased())
    }

    static func shortPath(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path == home { return "~" }
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    static func build(view: [String: Any], titles: [String: String], foreground: [String: String],
                      cwds: [String: String], shells: [String: String],
                      status: [String: [String: Activity]]) -> SessionViewModel {
        let active = view["active_window_id"] as? String
        var tabs: [TabInfo] = []
        for window in view["windows"] as? [[String: Any]] ?? [] {
            guard let id = window["window_id"] as? String else { continue }
            let label = window["label"] as? String ?? ""
            let focused = window["focused_block_id"] as? String
            var blockIDs: [String] = []
            for layer in window["layers"] as? [[String: Any]] ?? [] {
                for block in layer["blocks"] as? [[String: Any]] ?? [] {
                    if let b = block["block_id"] as? String { blockIDs.append(b) }
                }
            }
            let custom = isDefaultLabel(label) || label.isEmpty ? nil : label
            // Like Rex: a custom label wins; else "<program> <directory>", the program's own title if it set one.
            let derived: String? = focused.flatMap { block -> String? in
                if let t = titles[block] { return t }
                let program = foreground[block] ?? shells[block]
                let dir = cwds[block].map(shortPath)
                let joined = [program, dir].compactMap { $0 }.joined(separator: " ")
                return joined.isEmpty ? nil : joined
            }
            let title = custom ?? derived ?? label
            let activity = blockIDs.flatMap { status[$0]?.values.map { $0 } ?? [] }.max() ?? .idle
            tabs.append(TabInfo(windowID: id, title: title, customLabel: custom, isActive: id == active,
                                activity: activity, focusedBlockID: focused,
                                program: focused.flatMap { foreground[$0] ?? shells[$0] },
                                directory: focused.flatMap { cwds[$0] }.map(shortPath)))
        }
        var model = SessionViewModel(sessionID: view["session_id"] as? String ?? "",
                                     sessionLabel: view["label"] as? String ?? "", hostLabel: nil, tabs: tabs)
        let windows = view["windows"] as? [[String: Any]] ?? []
        let shown = windows.first(where: { $0["window_id"] as? String == active }) ?? windows.first
        if let window = shown {
            (model.panes, model.splits) = panes(of: window, titles: titles, foreground: foreground, cwds: cwds,
                                                shells: shells, status: status)
        }
        for window in windows where window["window_id"] as? String != shown?["window_id"] as? String {
            model.background += panes(of: window, titles: titles, foreground: foreground, cwds: cwds,
                                      shells: shells, status: status).0
        }
        return model
    }

    static func panes(of window: [String: Any], titles: [String: String], foreground: [String: String],
                      cwds: [String: String], shells: [String: String],
                      status: [String: [String: Activity]]) -> ([PaneInfo], [SplitInfo]) {
        let focused = window["focused_block_id"] as? String
        let tiledZoom = window["tiled_zoomed_block_id"] as? String
        let zoom = window["zoomed_block_id"] as? String
        var kinds: [String: Bool] = [:]
        for layer in window["layers"] as? [[String: Any]] ?? [] {
            for block in layer["blocks"] as? [[String: Any]] ?? [] {
                if let id = block["block_id"] as? String {
                    kinds[id] = (block["creator_name"] as? String ?? "com.superlogical.terminal") == "com.superlogical.terminal"
                }
            }
        }
        func pane(_ id: String, _ rect: UnitRect, floating: Bool) -> PaneInfo {
            PaneInfo(blockID: id, rect: rect, isFocused: id == focused, isZoomed: id == zoom || id == tiledZoom,
                     isFloating: floating, isTerminal: kinds[id] ?? true, title: titles[id],
                     program: foreground[id] ?? shells[id], directory: cwds[id].map(shortPath),
                     activity: status[id]?.values.max() ?? .idle)
        }
        // A zoomed block fills the window by itself.
        if let zoom, zoom != tiledZoom { return ([pane(zoom, .full, floating: false)], []) }
        var result: [PaneInfo] = []
        var splits: [SplitInfo] = []
        func firstLeaf(_ node: [String: Any], last: Bool) -> String? {
            if let id = node["block_id"] as? String { return id }
            guard let split = node["split"] as? [String: Any],
                  let next = split[last ? "after" : "before"] as? [String: Any] else { return nil }
            return firstLeaf(next, last: last)
        }
        func walk(_ node: [String: Any], _ rect: UnitRect, floating: Bool) {
            if let id = node["block_id"] as? String { result.append(pane(id, rect, floating: floating)); return }
            guard let split = node["split"] as? [String: Any],
                  let before = split["before"] as? [String: Any], let after = split["after"] as? [String: Any] else { return }
            let ratio = min(max(split["ratio"] as? Double ?? 0.5, 0.02), 0.98)
            let horizontal = (split["direction"] as? String ?? "horizontal") != "vertical"
            let r1: UnitRect, r2: UnitRect
            if horizontal {
                r1 = UnitRect(x: rect.x, y: rect.y, w: rect.w * ratio, h: rect.h)
                r2 = UnitRect(x: rect.x + rect.w * ratio, y: rect.y, w: rect.w * (1 - ratio), h: rect.h)
            } else {
                r1 = UnitRect(x: rect.x, y: rect.y, w: rect.w, h: rect.h * ratio)
                r2 = UnitRect(x: rect.x, y: rect.y + rect.h * ratio, w: rect.w, h: rect.h * (1 - ratio))
            }
            if !floating, let sid = split["split_id"] as? String,
               let b = firstLeaf(before, last: true), let a = firstLeaf(after, last: false) {
                splits.append(SplitInfo(splitID: sid, direction: horizontal ? .horizontal : .vertical, rect: rect,
                                        ratio: ratio, beforeBlockID: b, afterBlockID: a))
            }
            walk(before, r1, floating: floating)
            walk(after, r2, floating: floating)
        }
        for (index, layer) in (window["layers"] as? [[String: Any]] ?? []).enumerated() {
            if layer["state"] as? String == "minimized" { continue }
            let floating = index > 0 || (layer["kind"] as? String ?? "tiled") != "tiled"
            let bounds = (layer["bounds"] as? [Double]).flatMap { $0.count == 4 ? UnitRect($0) : nil } ?? .full
            if !floating, let tiledZoom {
                result.append(pane(tiledZoom, .full, floating: false))
                continue
            }
            if let layout = layer["layout"] as? [String: Any] { walk(layout, bounds, floating: floating) }
        }
        return (result, splits)
    }
}
