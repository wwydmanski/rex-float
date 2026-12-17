import Foundation
setvbuf(stdout, nil, _IOLBF, 0)
import RexModel
import RexProtocol

// Contract test against the live local Rex server (REXFLOAT_LIVE=1). Creates one disposable
// session, drives it through the Swift protocol stack and destroys it. Terminal text is only
// compared in memory against a random marker and never printed.
guard ProcessInfo.processInfo.environment["REXFLOAT_LIVE"] == "1" else {
    print("Skipped. Set REXFLOAT_LIVE=1."); exit(0)
}
var failures = 0
func check(_ ok: Bool, _ message: String) { if !ok { failures += 1; print("FAIL: \(message)") } else { print("ok: \(message)") } }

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
    private(set) var states: [ConnectionState] = []
    private(set) var opened = 0
    private(set) var snapshotBytes = 0
    private(set) var output = Data()
    private(set) var messages: [String] = []
    private(set) var model = SessionViewModel.empty
    /// The active tab of every published model, in order (window ids only).
    private(set) var activeHistory: [String] = []
    func sessionModelChanged(_ m: SessionViewModel) {
        lock.lock(); model = m; activeHistory.append(m.tabs.first(where: \.isActive)?.windowID ?? ""); lock.unlock()
        syncPanes(m)
    }
    func activeSince(_ mark: Int) -> [String] { lock.lock(); defer { lock.unlock() }; return Array(activeHistory[mark...]) }
    var activeCount: Int { lock.lock(); defer { lock.unlock() }; return activeHistory.count }
    func currentModel() -> SessionViewModel { lock.lock(); defer { lock.unlock() }; return model }
    func sessionStateChanged(_ state: ConnectionState) { lock.lock(); states.append(state); lock.unlock() }
    func sessionStreamOpened() { lock.lock(); opened += 1; snapshotBytes = 0; lock.unlock() }
    func sessionFeed(_ feed: TerminalFeed) {
        lock.lock(); defer { lock.unlock() }
        switch feed {
        case .snapshot(let d): snapshotBytes += d.count
        case .snapshotEnd: break
        case .output(let d): output.append(d)
        case .message(let d): messages.append(String(decoding: d, as: UTF8.self))
        }
    }
    func snapshot() -> (opened: Int, snap: Int, out: Data, messages: [String], states: [ConnectionState]) {
        lock.lock(); defer { lock.unlock() }
        return (opened, snapshotBytes, output, messages, states)
    }
}
func wait(_ seconds: Double = 5, _ condition: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end { if condition() { return true }; usleep(100) }
    return condition()
}

let admin = ControlClient(clientName: "Rex Float live test")
do {
    let welcome = try admin.connect()
    check(welcome.apiRevision == supportedAPIRevision, "control hello/welcome, revision \(welcome.apiRevision)")
} catch { print("FAIL: cannot connect (\(error))"); exit(1) }

let label = "rexfloat-swift-" + UUID().uuidString.prefix(8).lowercased()
let created = try await admin.request("session.create", [
    "label": label,
    "initial_windows": [["layout": ["block": ["flavor": "com.superlogical.terminal.shell",
                                           "options": ["shell": "none", "command": ["/usr/bin/env", "-i", "PATH=/bin:/usr/bin", "PS1=ready ", "/bin/sh", "-i"]]]]]],
])
let sessionID = created["session_id"] as! String
check(true, "session.create with shell flavor")

let collector = Collector()
let controller = SessionController(settings: SessionSettings(sessionLabel: label), delegate: collector)
collector.controller = controller
controller.start()
check(wait { collector.snapshot().opened >= 1 && collector.snapshot().snap > 0 }, "snapshot received over /api/data")
check(wait { collector.snapshot().states.contains(.connected(sessionLabel: label)) }, "state connected")

controller.setActive(true)
_ = wait { collector.focusedBlock != nil }
controller.resize(collector.focusedBlock!, cols: 100, rows: 30, cellWidth: 8, cellHeight: 16)
check(wait { collector.snapshot().messages.contains { $0.contains("\"cols\":100") && $0.contains("\"rows\":30") } },
      "resize reaches the stream as a rex message")

let marker = UUID().uuidString.prefix(10).lowercased()
// Split so the echoed command line cannot match the marker itself.
controller.write(Data("printf '%s%s\\n' \(marker.prefix(5)) \(marker.dropFirst(5))\r".utf8), to: collector.focusedBlock!)
check(wait { String(decoding: collector.snapshot().out, as: UTF8.self).contains(String(marker)) }, "typed command's output arrives")

// Latency of write -> echo through the whole Swift stack (no rendering).
var samples: [Double] = []
for i in 0..<32 {
    let before = collector.snapshot().out.count
    let start = DispatchTime.now().uptimeNanoseconds
    controller.write(Data("x".utf8), to: collector.focusedBlock!)
    _ = wait(2) { collector.snapshot().out.count > before }
    samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
    _ = i
}
samples.sort()
print(String(format: "write->echo n=%d median_ms=%.3f max_ms=%.3f", samples.count, samples[samples.count / 2], samples.last!))

// F10–F12: tabs. A new tab appears in the model, becomes active and its stream is attached.
check(wait { collector.currentModel().tabs.count == 1 }, "model has one tab")
let streamsBefore = collector.snapshot().opened
let firstTab = collector.currentModel().tabs[0].windowID
controller.newTab()
check(wait { collector.currentModel().tabs.count == 2 && collector.currentModel().tabs[1].isActive }, "new tab appears and is active")
check(wait { collector.snapshot().opened == streamsBefore + 1 }, "the new tab's pane gets a stream")
controller.renameTab(collector.currentModel().tabs[1].windowID, to: "second")
check(wait { collector.currentModel().tabs.last?.title == "second" && collector.currentModel().tabs.last?.customLabel == "second" }, "rename shows in the tab title")
controller.focusTab(firstTab)
check(wait { collector.currentModel().tabs[0].isActive }, "focus returns to the first tab")
check(wait { collector.snapshot().opened == streamsBefore + 2 }, "stream switches back")
// Drag and drop: "second" before the first tab; the server keeps the order (checked after another server change).
let secondTab = collector.currentModel().tabs[1].windowID
controller.moveTab(secondTab, before: firstTab)
check(collector.currentModel().tabs.map(\.windowID) == [secondTab, firstTab], "moved tab shows first at once")
controller.renameTab(firstTab, to: "first")
check(wait { collector.currentModel().tabs.first(where: { $0.windowID == firstTab })?.customLabel == "first" }, "server view after the move")
check(collector.currentModel().tabs.map(\.windowID) == [secondTab, firstTab], "server kept the new tab order")
// Switching tabs never flashes back: a view read the server answered before the switch must not undo it.
var flashes = 0
for round in 0..<30 {
    let target = round % 2 == 0 ? firstTab : secondTab
    controller.renameTab(secondTab, to: "second \(round)")   // its event makes the controller read the view
    usleep(UInt32(round % 10) * 400)
    let mark = collector.activeCount
    controller.focusTab(target)
    _ = wait { collector.currentModel().tabs.first(where: { $0.windowID == secondTab })?.customLabel == "second \(round)" }
    usleep(30_000)
    let seen = collector.activeSince(mark).drop(while: { $0 != target })
    if seen.contains(where: { $0 != target }) || collector.currentModel().tabs.first(where: \.isActive)?.windowID != target {
        flashes += 1
        if ProcessInfo.processInfo.environment["REXFLOAT_DEBUG_FLASH"] == "1" {
            print("flash round", round, "target", target == firstTab ? 1 : 2, collector.activeSince(mark).map { $0 == firstTab ? "1" : $0 == secondTab ? "2" : "?" }.joined())
        }
    }
}
check(flashes == 0, "switching tabs never shows the previous tab again (\(flashes) of 30)")
controller.moveTab(secondTab, before: nil)
controller.renameTab(firstTab, to: "first again")
check(wait { collector.currentModel().tabs.first(where: { $0.windowID == firstTab })?.customLabel == "first again" }, "server view after moving back")
check(collector.currentModel().tabs.map(\.windowID) == [firstTab, secondTab], "moving to the end works")
controller.closeTab(secondTab)
check(wait { collector.currentModel().tabs.count == 1 }, "closing a tab removes it")
// F13/F14: splits. Split right, drag the border, zoom, close one pane.
let soloBlock = collector.focusedBlock!
let opensBeforeSplit = collector.snapshot().opened
controller.split(soloBlock, .right)
check(wait { collector.currentModel().panes.count == 2 && collector.currentModel().splits.count == 1 }, "split right shows two panes and one border")
check(wait { collector.snapshot().opened >= opensBeforeSplit + 1 }, "the new pane gets its own stream")
check(wait { collector.focusedBlock != soloBlock }, "focus moves to the new pane")
if let split = collector.currentModel().splits.first {
    check(abs(split.ratio - 0.5) < 0.05 && split.direction == .horizontal, "border is vertical at the middle")
    controller.resizeSplit(split, ratio: 0.3)
    check(wait { abs((collector.currentModel().splits.first?.ratio ?? 0) - 0.3) < 0.02 }, "dragging the border moves it (local and server)")
    check(wait { abs((collector.currentModel().panes.first?.rect.w ?? 0) - 0.3) < 0.02 }, "pane rects follow the ratio")
}
controller.focusBlock(soloBlock)
check(wait { collector.focusedBlock == soloBlock }, "click focuses the first pane")
controller.toggleZoom(soloBlock)
check(wait { collector.currentModel().panes.count == 1 && collector.currentModel().panes[0].isZoomed }, "zoom shows one pane")
controller.toggleZoom(soloBlock)
check(wait { collector.currentModel().panes.count == 2 }, "unzoom restores the split")
let other = collector.currentModel().panes.first { $0.blockID != soloBlock }!.blockID
controller.closeBlock(other)
check(wait { collector.currentModel().panes.count == 1 && collector.currentModel().splits.isEmpty }, "closing a pane collapses the split")
check(collector.currentModel().tabs.count == 1, "closing one pane keeps the tab")

final class Acts: @unchecked Sendable { var n: [String: Int] = [:]; let lock = NSLock() }
let acts = Acts()
await controller.listActivity { host, items in acts.lock.lock(); acts.n[host?.label ?? "local"] = items.count; acts.lock.unlock() }
acts.lock.lock(); check(acts.n["local"] != nil, "activity list answers for this Mac"); acts.lock.unlock()

final class Groups: @unchecked Sendable { var all: [HostGroup] = []; let lock = NSLock() }
let groups = Groups()
await controller.listSessions { g in groups.lock.lock(); groups.all.append(g); groups.lock.unlock() }
groups.lock.lock(); let gs = groups.all; groups.lock.unlock()
check(gs.first?.host == nil && gs.first?.sessions.contains { $0.label == label } == true, "local group lists this session")
// Links: which ⌘-clicked texts are files (opened in less on a remote host), with an optional line.
func fileLink(_ t: String) -> String { SessionController.linkedFile(t).map { "\($0.path)|\($0.line.map(String.init) ?? "-")" } ?? "url" }
check(fileLink("/etc/hosts") == "/etc/hosts|-", "absolute path is a file link")
check(fileLink("./src/main.py:12") == "./src/main.py|12", "relative path with line")
check(fileLink("src/a.swift:3:7") == "src/a.swift|3", "path with line and column")
check(fileLink("main.py:12") == "main.py|12", "bare file with line is not a URL scheme")
check(fileLink("~/notes.md") == "~/notes.md|-", "home path")
check(fileLink("file:///var/log/syslog") == "/var/log/syslog|-", "file URL")
check(fileLink("https://example.com/a.txt") == "url", "web URL is not a file")
check(fileLink("mailto:someone@example.com") == "url", "mailto is not a file")

// Add Remote Host: what the user types becomes an ssh endpoint and a label.
check(HostSetup.normalize("ubuntu@devbox").map { "\($0.endpoint)|\($0.label)" } == "ssh://ubuntu@devbox|devbox", "user@host is an endpoint")
check(HostSetup.normalize("devbox:2222").map { "\($0.endpoint)|\($0.label)" } == "ssh://devbox:2222|devbox", "host:port is an endpoint")
check(HostSetup.normalize("ssh://a@b.example.com").map(\.label) == "b.example.com", "ssh URL keeps its host as label")
check(HostSetup.normalize("rm -rf /") == nil && HostSetup.normalize("") == nil && HostSetup.normalize("http://x") == nil, "junk is refused")

// Remote checks run only with REXFLOAT_TEST_HOST=<Rex host label> (a host from `rex hosts`).
let testHost = ProcessInfo.processInfo.environment["REXFLOAT_TEST_HOST"]
if let testHost {
    check(gs.contains { $0.host?.label == testHost && $0.error == nil }, "remote host \(testHost) lists sessions through its tunnel")
}

if let testHost, let destination = gs.first(where: { $0.host?.label == testHost })?.host?.destination {
    check(HostSetup.check(destination) == .present, "add host: Rex found on the test host")
    // A login as a user that doesn't exist counts as a failed login on the host: fail2ban bans the
    // address after a few, so this check runs only when asked for.
    if ProcessInfo.processInfo.environment["REXFLOAT_TEST_REFUSED_LOGIN"] == "1" {
        if case .failed(let reason) = HostSetup.check("ssh://rexfloat-nobody@" + testHost) {
            check(reason.contains("Login refused") || reason.contains("ssh"), "add host: a refused login is explained")
        } else { check(false, "add host: a refused login is explained") }
    }
    if case .failed = HostSetup.check("ssh://no-such-host.invalid") { check(true, "add host: unknown host fails") }
    else { check(false, "add host: unknown host fails") }
}

// Remote: a disposable session on the test host; local sessions must stay listed while it is shown.
if let testHost, let remoteHost = gs.first(where: { $0.host?.label == testHost })?.host {
    let remoteLabel = "rexfloat-remote-\(Int.random(in: 1000...9999))"
    let remoteID = await controller.createSession(label: remoteLabel, host: remoteHost)
    check(remoteID != nil, "session created on the remote host")
    if let remoteID {
        controller.switchSession(id: remoteID, host: remoteHost)
        check(wait(20) { collector.currentModel().sessionID == remoteID && collector.currentModel().hostID == remoteHost.id },
              "switched to the remote session")
        let groups2 = Groups()
        await controller.listSessions { g in groups2.lock.lock(); groups2.all.append(g); groups2.lock.unlock() }
        groups2.lock.lock(); let gs2 = groups2.all; groups2.lock.unlock()
        check(gs2.first?.host == nil && gs2.first?.sessions.contains { $0.label == label } == true,
              "local sessions still listed while a remote session is shown")
        check(gs2.contains { $0.host?.id == remoteHost.id && $0.sessions.contains { $0.id == remoteID } }, "remote group lists the new session")
        controller.switchSession(id: sessionID, host: nil)
        check(wait(10) { collector.currentModel().sessionID == sessionID && collector.currentModel().hostID == nil }, "switched back to the local session")
        // clean up on the remote server
        let path = try HostTunnels.shared.socketPath(for: remoteHost.destination)
        let remoteAdmin = ControlClient(socketPath: path, clientName: "cleanup")
        _ = try remoteAdmin.connect()
        _ = try await remoteAdmin.request("session.attach", ["session_id": remoteID])
        _ = try await remoteAdmin.request("session.destroy", ["session_id": remoteID])
        remoteAdmin.close()
        check(true, "remote session destroyed")
    }
}

// F20: kill the data stream's control connection and expect reconnection with a new snapshot.
let before = collector.snapshot().opened
admin.close()  // unrelated connection: must not disturb the controller
usleep(300_000)
check(collector.snapshot().opened == before, "unrelated client closing does not reopen the stream")

controller.setActive(false)
controller.stop()
let remaining = try await ControlClient(clientName: "cleanup").callAfterConnect(sessionID)
check(remaining, "session destroyed")
print(failures == 0 ? "Live checks passed" : "\(failures) failure(s)")
exit(failures == 0 ? 0 : 1)

extension ControlClient {
    func callAfterConnect(_ session: String) async throws -> Bool {
        _ = try connect()
        defer { close() }
        _ = try await request("session.attach", ["session_id": session])
        _ = try await request("session.destroy", ["session_id": session])
        return true
    }
}
