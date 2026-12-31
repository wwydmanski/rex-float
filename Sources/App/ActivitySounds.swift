import AppKit
import RexModel
import RexProtocol

/// Rex's activity sounds for every session, not only the shown one: a sound when a program finishes,
/// waits for the user (a permission or a question) or fails. The local server is always watched; a remote
/// host while its ssh tunnel is up (a session there was opened), so no ssh is started for this alone.
@MainActor
final class ActivitySounds {
    static let shared = ActivitySounds()
    static var enabled: Bool { State.load().activitySounds ?? true }

    private var watchers: [String: ActivityWatcher] = [:]
    /// Any program's state changed somewhere watched (the activity list reloads at once).
    var onStatusChange: (() -> Void)?
    private var lastPlayed = Date.distantPast

    func start() {
        watch(key: "local") { defaultSocketPathIfPresent() }
    }

    /// A remote host whose tunnel the app opened: watch it while the tunnel stays up.
    func watch(host: RemoteHost) {
        let destination = host.destination
        watch(key: "host:" + host.id) { HostTunnels.shared.existingSocketPath(for: destination) }
    }

    func stop() { watchers.values.forEach { $0.stop() }; watchers = [:] }

    private func watch(key: String, socketPath: @escaping @Sendable () -> String?) {
        guard watchers[key] == nil else { return }
        let watcher = ActivityWatcher(socketPath: socketPath) { state, _, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    ActivitySounds.shared.onStatusChange?()
                    if [.done, .blocked, .error].contains(state) { ActivitySounds.shared.play(state) }
                }
            }
        }
        watchers[key] = watcher
        watcher.start()
    }

    func play(_ state: Activity) {
        guard Self.enabled else { return }
        // Several programs reporting together (a tab of agents finishing) make one sound.
        guard Date().timeIntervalSince(lastPlayed) > 0.7 else { return }
        lastPlayed = Date()
        let name: String
        switch state {
        case .blocked: name = "Ping"
        case .error: name = "Basso"
        default: name = "Glass"
        }
        if ProcessInfo.processInfo.environment["REXFLOAT_DEBUG_SOUNDS"] == "1" { print("debug: sound", name); fflush(stdout) }
        NSSound(named: NSSound.Name(name))?.play()
    }
}

private func defaultSocketPathIfPresent() -> String? {
    FileManager.default.fileExists(atPath: defaultSocketPath) ? defaultSocketPath : nil
}
