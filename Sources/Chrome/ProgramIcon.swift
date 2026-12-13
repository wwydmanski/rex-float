import AppKit

/// The icon a tab (and a pane header) shows for the program in its focused pane.
///
/// Rex.app ships ~180 program glyphs (Claude, Codex, Antigravity, Neovim, git, ...) in an asset catalog.
/// We read them at runtime from the Rex.app installed on this Mac (public Bundle API, nothing copied
/// into Rex Float). Without Rex.app, or for a program Rex has no glyph for, an SF Symbol stands in.
public enum ProgramIcon {
    public static let terminal = "terminal"

    /// Draws the icon for `program` (the foreground process name; nil or a shell: the terminal),
    /// centered in `rect`, monochrome glyphs in `tint`.
    public static func draw(program: String?, in rect: NSRect, tint: NSColor) {
        let name = processName(program)
        if let glyph = RexGlyphs.shared.image(for: name) {
            glyph.draw(in: rect, tint: tint)
            return
        }
        drawSymbol(fallbackSymbol(for: name), in: rect, tint: tint)
    }

    /// "claude", "python3.12", "-fish" → a lowercase name without a leading dash.
    static func processName(_ program: String?) -> String? {
        guard let raw = program?.trimmingCharacters(in: CharacterSet(charactersIn: "- ")).lowercased(), !raw.isEmpty
        else { return nil }
        return raw.split(separator: " ").first.map(String.init) ?? raw
    }

    // MARK: SF Symbols, when Rex.app's glyphs are not available

    private static func fallbackSymbol(for name: String?) -> String {
        guard let name else { return terminal }
        for (names, symbol) in fallback where names.contains(name) {
            return NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil ? symbol : terminal
        }
        return terminal
    }

    private static let fallback: [(Set<String>, String)] = [
        (["claude", "codex", "agy", "gemini", "opencode", "amp", "aider", "cursor-agent", "goose", "crush"], "sparkles"),
        (["vim", "nvim", "vi", "hx", "emacs", "nano", "micro", "kak"], "pencil.line"),
        (["ssh", "mosh", "et", "sftp", "scp", "rsync"], "network"),
        (["git", "lazygit", "tig", "gitui", "gh", "jj"], "arrow.triangle.branch"),
        (["htop", "top", "btop"], "gauge.with.dots.needle.33percent"),
        (["docker", "podman", "kubectl", "k9s"], "cube"),
        (["psql", "mysql", "sqlite3", "redis-cli", "duckdb"], "cylinder"),
        (["man", "less", "more"], "book"),
    ]

    private static func drawSymbol(_ name: String, in rect: NSRect, tint: NSColor) {
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: min(rect.height, 22) * 0.5, weight: .medium)) else { return }
        let image = NSImage(size: base.size, flipped: false) { frame in
            base.draw(in: frame); tint.set(); frame.fill(using: .sourceAtop); return true
        }
        image.draw(in: NSRect(x: rect.midX - base.size.width / 2, y: rect.midY - base.size.height / 2,
                              width: base.size.width, height: base.size.height),
                   from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}

/// One of Rex.app's glyphs: monochrome ones are drawn in the chrome's color, colored ones as they are.
struct RexGlyph {
    let image: NSImage
    let monochrome: Bool

    func draw(in rect: NSRect, tint: NSColor) {
        let side = min(rect.width, rect.height)
        let target = NSRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side)
        let source = monochrome ? NSImage(size: image.size, flipped: false) { frame in
            image.draw(in: frame); tint.set(); frame.fill(using: .sourceAtop); return true
        } : image
        source.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}

/// Rex.app's program glyphs (`block-glyph-<name>` in SuperBlockIcons), looked up by process name.
final class RexGlyphs {
    static let shared = RexGlyphs()

    private let bundle: Bundle?
    private var cache: [String: RexGlyph?] = [:]

    private init() {
        let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.superlogical.rex")
            ?? URL(fileURLWithPath: "/Applications/Rex.app")
        bundle = Bundle(url: app.appendingPathComponent("Contents/Resources/SuperBlockIcons_SuperBlockIcons.bundle"))
    }

    /// Process names whose glyph has another name. Anything else tries `block-glyph-<name>` as is.
    private static let aliases: [String: String] = [
        "agy": "antigravity", "antigravity": "antigravity", "claude-code": "claude",
        "nvim": "neovim", "vi": "vim", "kak": "kakoune", "subl": "sublime",
        "ipython": "python", "pip": "python", "pip3": "python",
        "psql": "postgres", "pgcli": "postgres", "postgres": "postgres", "sqlite3": "sqlite",
        "redis-cli": "redis", "redis-server": "redis",
        "kubectl": "kube", "kubectx": "kube", "docker-compose": "docker",
        "curl": "shell-curl", "wget": "shell-curl", "man": "shell-manual",
        "cursor-agent": "cursor", "gh": "github", "glab": "gitlab",
        "lazygit": "git", "tig": "git", "gitui": "git",
        "npm": "node", "npx": "node", "pnpx": "pnpm", "bunx": "bun", "uvx": "uv",
        "cargo": "rust", "rustc": "rust", "rustup": "rust", "swiftc": "swift", "xcodebuild": "xcode",
        "tofu": "terraform", "nu": "nushell", "irb": "ruby", "iex": "elixir", "mix": "elixir",
        "tail": "log", "journalctl": "log", "lnav": "log",
        "llama-server": "llama-cpp", "llama-cli": "llama-cpp", "kiro-cli": "kiro",
        "gcc": "gnu", "make": "gnu", "clang++": "clang", "btm": "btop",
        "sh": "terminal", "bash": "terminal", "zsh": "terminal", "fish": "terminal", "nushell": "terminal",
        "dash": "terminal", "ksh": "terminal", "tcsh": "terminal", "csh": "terminal", "login": "terminal",
    ]

    func image(for name: String?) -> RexGlyph? {
        guard let bundle else { return nil }
        let name = name ?? "terminal"
        if let hit = cache[name] { return hit }
        var key = Self.aliases[name] ?? name
        if Self.aliases[name] == nil, key.hasPrefix("python") { key = "python" }
        let glyph = bundle.image(forResource: "block-glyph-\(key)").map { RexGlyph(image: $0, monochrome: Self.isMonochrome($0)) }
        cache[name] = glyph
        return glyph
    }

    /// No saturated pixel: a one-color glyph meant to be tinted (Claude, Codex, the terminal).
    private static func isMonochrome(_ image: NSImage) -> Bool {
        let side = 32
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return true }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()
        guard let data = rep.bitmapData else { return true }
        var colored = 0
        for i in 0..<(side * side) {
            let p = data + i * 4
            guard p[3] > 40 else { continue }
            let mx = max(p[0], p[1], p[2]), mn = min(p[0], p[1], p[2])
            if Int(mx) - Int(mn) > 40 { colored += 1 }
        }
        return colored < 4
    }
}
