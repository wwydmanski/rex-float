import AppKit

/// The icon a tab shows for the program running in its focused pane: Claude's starburst for `claude`,
/// a symbol for common tools (editors, ssh, git, ...), the terminal for a shell or anything unknown.
public enum ProgramIcon {
    public enum Kind: Equatable {
        case claude
        case symbol(String)
    }

    /// `program` is the foreground process name the model reports (nil or a shell: the terminal).
    public static func kind(for program: String?) -> Kind {
        guard let raw = program?.lowercased(), !raw.isEmpty else { return .symbol(terminal) }
        let name = raw.split(separator: " ").first.map(String.init) ?? raw
        if name == "claude" || name == "claude-code" { return .claude }
        for (names, symbol) in table where names.contains(name) { return .symbol(symbol) }
        if name.hasPrefix("python") || name.hasPrefix("ipython") { return .symbol("chevron.left.forwardslash.chevron.right") }
        return .symbol(terminal)
    }

    public static let terminal = "terminal"

    private static let table: [(Set<String>, String)] = [
        (["vim", "nvim", "vi", "hx", "helix", "emacs", "nano", "micro", "kak", "pico"], "pencil.line"),
        (["ssh", "mosh", "et", "telnet", "sftp", "scp", "rsync"], "network"),
        (["git", "lazygit", "tig", "gitui", "gh"], "arrow.triangle.branch"),
        (["htop", "top", "btop", "btm", "glances", "atop", "nvtop", "bpytop"], "gauge.with.dots.needle.33percent"),
        (["node", "npm", "npx", "pnpm", "yarn", "bun", "bunx", "deno"], "shippingbox"),
        (["docker", "podman", "kubectl", "k9s", "helm", "lazydocker"], "cube"),
        (["make", "cmake", "ninja", "cargo", "go", "swift", "swiftc", "gradle", "mvn", "xcodebuild", "rustc", "gcc", "clang"], "hammer"),
        (["psql", "mysql", "sqlite3", "redis-cli", "mongosh", "duckdb", "pgcli", "mycli", "usql"], "cylinder"),
        (["man", "less", "more", "bat", "most", "glow"], "book"),
        (["ruby", "irb", "lua", "luajit", "julia", "ghci", "R", "r", "node-repl", "elixir", "iex", "perl"], "chevron.left.forwardslash.chevron.right"),
        (["tail", "journalctl", "lnav", "stern"], "text.alignleft"),
        (["ranger", "yazi", "nnn", "lf", "mc", "vifm", "broot"], "folder"),
        (["codex", "aider", "gemini", "opencode", "amp", "cursor-agent", "goose", "crush"], "sparkles"),
        (["tmux", "zellij", "screen"], "rectangle.split.2x1"),
        (["curl", "wget", "http", "xh"], "arrow.down.circle"),
        (["ping", "mtr", "traceroute", "nc", "ncat", "socat", "dig", "nslookup"], "dot.radiowaves.left.and.right"),
        (["watch", "sleep"], "clock"),
        (["brew", "apt", "apt-get", "pip", "pip3", "uv", "pipx", "port", "nix", "dnf", "pacman"], "shippingbox.circle"),
    ]

    /// Claude's starburst: terracotta rays of uneven length around a point, sized to fit `rect`.
    public static func drawClaude(in rect: NSRect) {
        let center = NSPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) / 2
        let lengths: [CGFloat] = [1, 0.80, 0.94, 0.76, 0.98, 0.84, 0.92, 0.78, 1, 0.82, 0.90, 0.74]
        NSColor(srgbRed: 0.851, green: 0.467, blue: 0.341, alpha: 1).setStroke()
        for (i, length) in lengths.enumerated() {
            let angle = CGFloat(i) * .pi / 6 + 0.13
            let ray = NSBezierPath()
            ray.lineWidth = max(radius * 0.22, 1.3)
            ray.lineCapStyle = .round
            ray.move(to: NSPoint(x: center.x + cos(angle) * radius * 0.12, y: center.y + sin(angle) * radius * 0.12))
            ray.line(to: NSPoint(x: center.x + cos(angle) * radius * length, y: center.y + sin(angle) * radius * length))
            ray.stroke()
        }
    }
}
