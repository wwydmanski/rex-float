import AppKit
import Foundation

/// Where adding a remote host stands, for the switcher's rows.
public enum AddHostStep: Equatable, Sendable {
    case checking(String)
    /// ssh works but Rex is not on the host: installing it is the user's call.
    case needsInstall(String)
    case installing(String)
    case done(String)
    case failed(String)
}

/// Adds a remote host from `user@host`: checks ssh, and when Rex is missing there installs it with Rex's
/// own `rex server install` (no sudo, starts at boot, adds the host). Runs the user's ssh in BatchMode, so
/// nothing ever prompts; ssh's own message is shown when it refuses.
public enum HostSetup {
    /// "user@host", "host:2222" or "ssh://user@host" → ("ssh://…", label).
    public static func normalize(_ text: String) -> (endpoint: String, label: String)? {
        var endpoint = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !endpoint.isEmpty, !endpoint.contains(" ") else { return nil }
        if !endpoint.contains("://") { endpoint = "ssh://" + endpoint }
        guard endpoint.hasPrefix("ssh://") else { return nil }
        let hostPart = endpoint.dropFirst("ssh://".count).split(separator: "@").last.map(String.init) ?? ""
        let label = String(hostPart.split(separator: ":").first ?? "").prefix(64)
        guard !label.isEmpty, label.allSatisfy({ $0.isLetter || $0.isNumber || "-._".contains($0) }) else { return nil }
        return (endpoint, String(label))
    }

    public enum Presence: Equatable, Sendable { case present, missing, failed(String) }

    /// Logs in once and asks whether `rex` is there.
    public static func check(_ endpoint: String) -> Presence {
        let script = #"if command -v rex >/dev/null 2>&1 || [ -x "$HOME/.local/bin/rex" ]; then echo rex-present; else echo rex-missing; fi"#
        let result = run("/usr/bin/ssh", ["-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "--", endpoint, "sh -c '\(script)'"], timeout: 30)
        if result.output.contains("rex-present") {
            // dev: see the install step's rows without a machine that lacks Rex (installs nothing).
            if ProcessInfo.processInfo.environment["REXFLOAT_DEBUG_PRETEND_MISSING"] == "1" { return .missing }
            return .present
        }
        if result.output.contains("rex-missing") { return .missing }
        return .failed(explain(result.errors, status: result.status))
    }

    /// `rex server install --yes --label LABEL ENDPOINT`. Returns nil on success, else why it failed.
    public static func install(_ endpoint: String, label: String, rexAppPath: String?) -> String? {
        guard let rex = cli(rexAppPath: rexAppPath) else { return "The rex command was not found on this Mac (is Rex installed?)" }
        let result = run(rex, ["server", "install", "--yes", "--label", label, endpoint], timeout: 600)
        if result.status == 0 { return nil }
        return lastLine(result.errors) ?? lastLine(result.output) ?? "rex server install failed (exit \(result.status))"
    }

    /// The `rex` CLI that ships with Rex.app (the app has no shell PATH).
    static func cli(rexAppPath: String?) -> String? {
        var candidates: [String] = []
        let app = rexAppPath.map { URL(fileURLWithPath: $0) }
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.superlogical.rex")
            ?? URL(fileURLWithPath: "/Applications/Rex.app")
        candidates.append(app.appending(path: "Contents/Helpers/Rex Server.rex/Contents/MacOS/rex").path)
        let home = NSHomeDirectory()
        candidates += [home + "/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex",
                       home + "/.local/bin/rex", "/opt/homebrew/bin/rex", "/usr/local/bin/rex"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// ssh's refusal in words a person can act on.
    static func explain(_ errors: String, status: Int32) -> String {
        let line = lastLine(errors) ?? "ssh failed (exit \(status))"
        if errors.contains("Host key verification failed") || errors.contains("REMOTE HOST IDENTIFICATION HAS CHANGED") {
            return "Unknown or changed host key: run ssh once in Terminal to trust it, then try again."
        }
        if errors.contains("Permission denied") {
            let reason = line.hasSuffix(".") ? String(line.dropLast()) : line
            return "Login refused (\(reason)). Add your key to ssh-agent or the host's authorized_keys."
        }
        return line
    }

    static func lastLine(_ text: String) -> String? {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.last { !$0.isEmpty }
            .map { String($0.prefix(200)) }
    }

    /// Runs a program without a terminal (nothing can prompt); returns its exit status and both outputs.
    static func run(_ path: String, _ arguments: [String], timeout: TimeInterval) -> (status: Int32, output: String, errors: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let out = Pipe(), err = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        process.standardError = err
        do { try process.run() } catch { return (-1, "", "could not start \(URL(fileURLWithPath: path).lastPathComponent)") }
        try? out.fileHandleForWriting.close()
        try? err.fileHandleForWriting.close()
        final class Box: @unchecked Sendable { var out = Data(); var err = Data() }
        let box = Box()
        let group = DispatchGroup()
        group.enter(); DispatchQueue.global().async { box.out = out.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        group.enter(); DispatchQueue.global().async { box.err = err.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        if group.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            return (-1, "", "timed out after \(Int(timeout)) s")
        }
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: box.out, as: UTF8.self), String(decoding: box.err, as: UTF8.self))
    }
}
