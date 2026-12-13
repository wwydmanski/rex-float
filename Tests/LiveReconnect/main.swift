import Foundation
import RexModel
import RexProtocol

// F20 on the live server: the controller reaches Rex through a relay we can cut, loses the
// connection, shows "disconnected", then reconnects and receives a fresh snapshot.
setvbuf(stdout, nil, _IOLBF, 0)
guard ProcessInfo.processInfo.environment["REXFLOAT_LIVE"] == "1" else { print("Skipped. Set REXFLOAT_LIVE=1."); exit(0) }
var failures = 0
func check(_ ok: Bool, _ message: String) { if !ok { failures += 1 }; print((ok ? "ok: " : "FAIL: ") + message) }

final class Collector: SessionControllerDelegate, @unchecked Sendable {
    weak var controller: SessionController?
    private var openPanes: Set<String> = []
    /// Does what the app does: one pane stream per pane of the model.
    private func syncPanes(_ m: SessionViewModel) {
        let wanted = Set(m.panes.filter(\.isTerminal).map(\.blockID))
        lock.lock()
        let added = wanted.subtracting(openPanes), removed = openPanes.subtracting(wanted)
        openPanes = wanted
        lock.unlock()
        for id in removed { controller?.closePane(id) }
        for id in added {
            controller?.openPane(id, onOpened: { [weak self] in self?.sessionStreamOpened() },
                                 onFeed: { [weak self] feed in self?.sessionFeed(feed) }, onFinished: {})
        }
    }
    var focusedBlock: String? { currentModel().panes.first(where: \.isFocused)?.blockID ?? currentModel().panes.first?.blockID }
    private let lock = NSLock()
    var states: [ConnectionState] = []
    var opened = 0
    var output = Data()
    private let lock2 = NSLock()
    private var model = SessionViewModel.empty
    func currentModel() -> SessionViewModel { lock2.lock(); defer { lock2.unlock() }; return model }
    func sessionModelChanged(_ m: SessionViewModel) { lock2.lock(); model = m; lock2.unlock(); syncPanes(m) }
    func sessionStateChanged(_ state: ConnectionState) { lock.lock(); states.append(state); lock.unlock() }
    func sessionStreamOpened() { lock.lock(); opened += 1; lock.unlock() }
    func sessionFeed(_ feed: TerminalFeed) { lock.lock(); if case .output(let d) = feed { output.append(d) }; lock.unlock() }
    func read<T>(_ body: (Collector) -> T) -> T { lock.lock(); defer { lock.unlock() }; return body(self) }
}
func wait(_ seconds: Double, _ condition: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end { if condition() { return true }; usleep(1000) }
    return condition()
}

let admin = ControlClient(clientName: "Rex Float reconnect test")
_ = try admin.connect()
let label = "rexfloat-reconnect-" + UUID().uuidString.prefix(8).lowercased()
let created = try await admin.request("session.create", [
    "label": label,
    "initial_windows": [["layout": ["block": ["flavor": "com.superlogical.terminal.shell",
                                           "options": ["shell": "none", "command": ["/usr/bin/env", "-i", "PATH=/bin:/usr/bin", "PS1=ready ", "/bin/sh", "-i"]]]]]],
])
let sessionID = created["session_id"] as! String

let relayPath = NSTemporaryDirectory() + "rexfloat-relay-\(getpid()).sock"
let relay = Process()
relay.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
relay.arguments = ["-I", "Tests/Support/relay.py", relayPath, defaultSocketPath]
try relay.run()
_ = wait(5) { FileManager.default.fileExists(atPath: relayPath) }

let collector = Collector()
let controller = SessionController(settings: SessionSettings(socketPath: relayPath, sessionLabel: label), delegate: collector)
collector.controller = controller
controller.start()
check(wait(8) { collector.read { $0.opened } == 1 }, "first stream opened through the relay")

// Server "goes down": refuse new connections and cut the existing ones.
FileManager.default.createFile(atPath: relayPath + ".down", contents: nil)
kill(relay.processIdentifier, SIGUSR1)
check(wait(5) { collector.read { c in c.states.contains { if case .disconnected = $0 { return true }; return false } } },
      "state shows disconnected after the connection is cut")
sleep(2)
check(collector.read { $0.opened } == 1, "no stream while the server is down")

// Server "comes back".
try? FileManager.default.removeItem(atPath: relayPath + ".down")
check(wait(10) { collector.read { $0.opened } == 2 }, "stream reopened with a new snapshot after the server is back")
check(wait(5) { collector.read { c in c.states.last == .connected(sessionLabel: label) } }, "state connected again")

let marker = UUID().uuidString.prefix(10).lowercased()
controller.write(Data("printf '%s%s\\n' \(marker.prefix(5)) \(marker.dropFirst(5))\r".utf8), to: collector.focusedBlock!)
check(wait(5) { String(decoding: collector.read { $0.output }, as: UTF8.self).contains(String(marker)) }, "input works after reconnect")

controller.stop()
relay.terminate()
try? FileManager.default.removeItem(atPath: relayPath)
let cleanup = ControlClient(clientName: "cleanup")
_ = try cleanup.connect()
_ = try await cleanup.request("session.attach", ["session_id": sessionID])
_ = try await cleanup.request("session.destroy", ["session_id": sessionID])
print(failures == 0 ? "Reconnect checks passed" : "\(failures) failure(s)")
exit(failures == 0 ? 0 : 1)
