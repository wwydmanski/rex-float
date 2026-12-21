import Foundation
import RexProtocol

/// A remote Rex server, as the local server lists it in `hosts.list`.
public struct RemoteHost: Equatable, Sendable, Codable {
    public let id: String
    public let label: String
    /// `ssh://user@host`: handed to the system `ssh` exactly as Rex's own client does.
    public let destination: String
    public init(id: String, label: String, destination: String) {
        self.id = id; self.label = label; self.destination = destination
    }
}

public struct SessionSummary: Equatable, Sendable {
    public let id: String
    public let label: String
    /// nil for the local Mac.
    public let host: RemoteHost?
}

public struct HostGroup: Equatable, Sendable {
    public let host: RemoteHost?
    public var sessions: [SessionSummary]
    public var error: String?
    /// A placeholder while the host's tunnel comes up.
    public var loading = false
    public var title: String { host?.label ?? "This Mac" }
}

public enum TunnelError: Error, CustomStringConvertible {
    case failed(String)
    public var description: String { if case .failed(let reason) = self { return reason }; return "failed" }
}

/// Reaches a remote Rex through `ssh -L <local unix socket>:<remote unix socket>`, the way Rex's
/// own CLI does (same flags, user's ssh config and keys, BatchMode so it never prompts).
/// No TCP port is opened locally; the socket lives in this app's private folder (mode 0700).
/// Terminal bytes travel only inside that tunnel.
public final class HostTunnels: @unchecked Sendable {
    public static let shared = HostTunnels()
    private let lock = NSLock()
    private var processes: [String: Process] = [:]
    /// The stdin of each tunnel's remote `cat`: kept open while the tunnel lives.
    private var holds: [String: Pipe] = [:]
    private var sockets: [String: String] = [:]

    private var directory: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appending(path: "Library/Application Support/rex-float/ssh")
    }

    /// Blocking: starts (or reuses) the tunnel, returns the local socket path.
    private var setupLocks: [String: NSLock] = [:]

    /// One tunnel per host even when the switcher, the activity list and a session ask at once.
    public func socketPath(for destination: String) throws -> String {
        lock.lock()
        let setup = setupLocks[destination] ?? NSLock()
        setupLocks[destination] = setup
        lock.unlock()
        setup.lock()
        defer { setup.unlock() }
        return try openTunnel(destination)
    }

    /// The local end of the host's tunnel if one is up; never opens one.
    public func existingSocketPath(for destination: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard let p = processes[destination], p.isRunning, let s = sockets[destination],
              FileManager.default.fileExists(atPath: s) else { return nil }
        return s
    }

    private func openTunnel(_ destination: String) throws -> String {
        lock.lock()
        if let p = processes[destination], p.isRunning, let s = sockets[destination],
           FileManager.default.fileExists(atPath: s) { lock.unlock(); return s }
        processes[destination]?.terminate()
        lock.unlock()

        // The remote socket path rarely changes: remember it and skip one ssh round trip next time.
        let remote = try cachedRemoteSocket(destination) ?? {
            let found = try remoteSocket(destination)
            rememberRemoteSocket(found, for: destination)
            return found
        }()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var hash: UInt64 = 5381
        for b in destination.utf8 { hash = hash &* 33 &+ UInt64(b) }
        // Per process: two Rex Float instances (or a test run) must not replace each other's socket.
        let local = directory.appending(path: String(hash, radix: 16) + "-\(getpid()).sock").path
        removeStaleSockets()

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        // A forced tty and a remote `cat` (instead of -N -T) make the connection interactive: ssh and
        // sshd then set TCP_NODELAY. Without it Nagle and delayed ACKs added one to two round trips to
        // every keystroke (median echo 300 ms vs 175 ms on a 160 ms link). The `cat` reads our pipe, so
        // it ends when the tunnel (or Rex Float) does.
        process.arguments = ["-tt", "-o", "ExitOnForwardFailure=yes", "-o", "StreamLocalBindUnlink=yes",
                             "-o", "StreamLocalBindMask=0177", "-o", "ServerAliveInterval=15",
                             "-o", "ServerAliveCountMax=5", "-o", "ControlMaster=no", "-o", "ControlPath=none",
                             "-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
                             "-L", "\(local):\(remote)", "--", destination, "cat"]
        let hold = Pipe()
        process.standardInput = hold
        process.standardOutput = FileHandle.nullDevice
        // ssh's own messages (e.g. "Permission denied (publickey)"), shown when the tunnel fails. The
        // remote `cat` prints nothing, so no terminal content can reach this pipe.
        let errors = Pipe()
        process.standardError = errors
        try? FileManager.default.removeItem(atPath: local)
        do { try process.run() } catch { throw TunnelError.failed("ssh could not start") }
        try? errors.fileHandleForWriting.close()  // reads end once ssh exits

        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if !process.isRunning {
                let text = String(decoding: errors.fileHandleForReading.availableData, as: UTF8.self)
                throw TunnelError.failed(Self.lastLine(text) ?? "ssh exited (\(process.terminationStatus))")
            }
            if FileManager.default.fileExists(atPath: local) {
                lock.lock(); processes[destination] = process; sockets[destination] = local; holds[destination] = hold; lock.unlock()
                return local
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        process.terminate()
        throw TunnelError.failed("ssh timed out")
    }

    static func lastLine(_ text: String) -> String? {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .last { !$0.isEmpty && !$0.hasPrefix("Pseudo-terminal") && !$0.hasPrefix("Connection to") }
            .map { String($0.prefix(160)) }
    }

    /// Sockets left by instances that are gone (their pid is in the name).
    private func removeStaleSockets() {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where name.hasSuffix(".sock") {
            guard let dash = name.lastIndex(of: "-"),
                  let pid = Int32(name[name.index(after: dash)...].dropLast(".sock".count)), pid != getpid() else { continue }
            if kill(pid, 0) != 0 && errno == ESRCH { try? FileManager.default.removeItem(atPath: directory.appending(path: name).path) }
        }
    }

    /// The tunnel answered nothing: drop it (the remote socket path stays remembered) so the next call opens a new one.
    public func reset(_ destination: String) {
        lock.lock()
        let p = processes.removeValue(forKey: destination); let socket = sockets.removeValue(forKey: destination)
        holds[destination] = nil
        lock.unlock()
        p?.terminate()
        if let socket { try? FileManager.default.removeItem(atPath: socket) }
    }

    private var remoteCacheURL: URL { directory.deletingLastPathComponent().appending(path: "remote-sockets.json") }

    private func cachedRemoteSocket(_ destination: String) -> String? {
        guard let data = FileManager.default.contents(atPath: remoteCacheURL.path),
              let map = try? JSONDecoder().decode([String: String].self, from: data) else { return nil }
        return map[destination]
    }

    private func rememberRemoteSocket(_ path: String?, for destination: String) {
        var map = (FileManager.default.contents(atPath: remoteCacheURL.path)).flatMap {
            try? JSONDecoder().decode([String: String].self, from: $0)
        } ?? [:]
        map[destination] = path
        try? FileManager.default.createDirectory(at: remoteCacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(map) { try? data.write(to: remoteCacheURL, options: .atomic) }
    }

    private var failures: [String: Int] = [:]

    /// A connection through the tunnel failed. One failure can be the remote server restarting; after
    /// three in a row the tunnel and the remembered path are dropped and found again.
    public func reportFailure(_ destination: String) {
        lock.lock(); failures[destination, default: 0] += 1; let n = failures[destination]!; lock.unlock()
        if n >= 3 { lock.lock(); failures[destination] = 0; lock.unlock(); invalidate(destination) }
    }

    public func reportSuccess(_ destination: String) {
        lock.lock(); failures[destination] = 0; lock.unlock()
    }

    /// The remembered socket path did not answer: ask the host again next time.
    public func invalidate(_ destination: String) {
        rememberRemoteSocket(nil, for: destination)
        lock.lock(); let p = processes.removeValue(forKey: destination); sockets[destination] = nil; holds[destination] = nil; lock.unlock()
        p?.terminate()
    }

    private func remoteSocket(_ destination: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        // sh -c so that it works whatever the remote login shell is (fish, for one).
        process.arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "--", destination,
                             "sh -c 'printf %s \"${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/rex/server.sock\"'"]
        let out = Pipe(), errors = Pipe()
        process.standardOutput = out
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { throw TunnelError.failed("ssh could not start") }
        try? errors.fileHandleForWriting.close()
        try? out.fileHandleForWriting.close()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0, let path = String(data: data, encoding: .utf8), path.hasPrefix("/") else {
            let text = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw TunnelError.failed(Self.lastLine(text) ?? "host unreachable (ssh exit \(process.terminationStatus))")
        }
        return path
    }

    public func closeAll() {
        lock.lock(); let all = processes.values; processes = [:]; sockets = [:]; holds = [:]; lock.unlock()
        all.forEach { $0.terminate() }
    }
}

/// One program that reported a status (OSC 7501), for the activity list (Rex.app's eye button).
public struct ActivityItem: Equatable, Sendable {
    public let sessionID: String
    public let sessionLabel: String
    public let host: RemoteHost?
    public let blockID: String
    public let state: Activity
    /// What to call it: the terminal's title, else the record's title, else the program.
    public let title: String
    public let app: String?
    public let updatedAt: Date?
}

/// The user's order of remote hosts (Rex keeps no order). The app loads and saves it; every list
/// of hosts is sorted by it, hosts it does not name last, in the server's order.
public final class HostOrder: @unchecked Sendable {
    public static let shared = HostOrder()
    private let lock = NSLock()
    private var _ids: [String] = []
    public var ids: [String] {
        get { lock.lock(); defer { lock.unlock() }; return _ids }
        set { lock.lock(); _ids = newValue; lock.unlock() }
    }
    public func sorted<T>(_ items: [T], id: (T) -> String?) -> [T] {
        let ids = self.ids
        func rank(_ item: T) -> Int { id(item).flatMap { ids.firstIndex(of: $0) } ?? Int.max }
        return items.enumerated().sorted { a, b in
            let (ra, rb) = (rank(a.element), rank(b.element))
            return ra != rb ? ra < rb : a.offset < b.offset
        }.map(\.element)
    }
}

/// One entry of Rex's host list, for the Settings window.
public struct HostRecord: Sendable, Equatable {
    public let id: String
    public var label: String
    public var endpoint: String
    /// Set for a host declared in the server's init.lua (removing it only hides it).
    public let source: String?
}
