import Foundation
import RexProtocol

public enum ConnectionState: Equatable, Sendable {
    case connecting
    case connected(sessionLabel: String)
    case disconnected(String)
    case incompatible(String)
}

public protocol SessionControllerDelegate: AnyObject, Sendable {
    /// Any thread.
    func sessionStateChanged(_ state: ConnectionState)
    /// Any thread: tabs, titles and activity changed. Always a full replacement.
    func sessionModelChanged(_ model: SessionViewModel)
}

public struct SessionSettings: Sendable {
    public var socketPath: String
    public var sessionLabel: String?
    /// Used when no label is configured: the session shown last time.
    public var preferredSessionID: String?
    /// Host of `preferredSessionID` when it was a remote session last time.
    public var preferredHost: RemoteHost?
    public init(socketPath: String = defaultSocketPath, sessionLabel: String? = nil, preferredSessionID: String? = nil) {
        self.socketPath = socketPath
        self.sessionLabel = sessionLabel
        self.preferredSessionID = preferredSessionID
    }
}

/// Keeps one Rex session mirrored: its control connection, the view (tabs, splits, titles,
/// activity) and one `PaneStream` per pane the app shows. Reconnects after a server restart (F20)
/// and reports each pane's size to the server (F18).
/// The server is the source of truth: nothing about the layout is guessed locally (RexModel rule).
public final class SessionController: @unchecked Sendable, PaneHost {
    private let settings: SessionSettings
    private weak var delegate: SessionControllerDelegate?
    /// Called (any thread) once a session was chosen: (id, label). Lets the app remember it.
    /// (session id, label, host or nil for this Mac).
    public var onSessionResolved: (@Sendable (String, String, RemoteHost?) -> Void)?
    private let lock = NSLock()

    private var thread: Thread?
    private var stopped = false
    private var control: ControlClient?
    private var panes: [String: PaneStream] = [:]
    private var attached = false
    private var pendingFocusBlock: String?
    private var sessionID: String?
    private var lastView: JSON?
    private var titles: [String: String] = [:]
    private var foreground: [String: String] = [:]
    private var shells: [String: String] = [:]
    private var cwds: [String: String] = [:]
    private var currentHost: RemoteHost?
    private var forcedHost: RemoteHost?
    private var socketPath: String
    private var status: [String: [String: Activity]] = [:]
    private var forcedSessionID: String?
    /// Only a session restored from last time may fall back to a local default; one the user picked stays.
    private var mayFallBack = false
    private var refreshing = false
    private var refreshAgain = false
    /// Changes shown before the server confirmed them (a tab switch, a move). A view the server sends meanwhile
    /// can still predate one, so it gets them applied again until it shows them, or until they time out.
    private var pendingEdits: [PendingEdit] = []
    private struct PendingEdit {
        let change: (inout JSON, inout [JSON]) -> Void
        let confirmed: (JSON) -> Bool
        let until: Date
        /// A newer edit with the same kind replaces it (the last tab or pane clicked wins).
        let kind: String?
    }
    private var knownBlocks: Set<String> = []
    private var active = false
    private var wake = DispatchSemaphore(value: 0)

    public init(settings: SessionSettings, delegate: SessionControllerDelegate) {
        self.settings = settings
        self.socketPath = settings.socketPath
        if let host = settings.preferredHost, let id = settings.preferredSessionID {
            forcedHost = host
            forcedSessionID = id
            mayFallBack = true
        }
        self.delegate = delegate
    }

    public func start() {
        lock.lock()
        guard thread == nil else { lock.unlock(); return }
        let t = Thread { [weak self] in self?.runForever() }
        t.name = "rexfloat.session"
        t.qualityOfService = .userInteractive
        thread = t
        lock.unlock()
        t.start()
    }

    public func stop() {
        lock.lock(); let d = localDirectory; localDirectory = nil; lock.unlock()
        d?.close()
        lock.lock()
        stopped = true
        let c = control, all = Array(panes.values)
        panes = [:]
        lock.unlock()
        all.forEach { $0.close() }
        c?.close()
        wake.signal()
    }

    // MARK: Panes (one stream per visible terminal block)

    /// Starts mirroring `blockID`. Callbacks run on the pane's stream thread: `onOpened` before the
    /// first feed of every (re)opened stream, `onFeed` in byte order, `onFinished` once after `closePane`.
    public func openPane(_ blockID: String,
                         onOpened: @escaping @Sendable () -> Void,
                         onFeed: @escaping @Sendable (TerminalFeed) -> Void,
                         onFinished: @escaping @Sendable () -> Void) {
        let pane = PaneStream(blockID: blockID, host: self, onOpened: onOpened, onFeed: onFeed, onFinished: onFinished)
        lock.lock()
        let old = panes[blockID]
        panes[blockID] = pane
        lock.unlock()
        old?.close()
    }

    public func closePane(_ blockID: String) {
        lock.lock(); let pane = panes.removeValue(forKey: blockID); lock.unlock()
        pane?.close()
    }

    public func write(_ data: Data, to blockID: String) {
        lock.lock(); let pane = panes[blockID]; lock.unlock()
        pane?.input.enqueue(data)
    }

    public func resize(_ blockID: String, cols: Int, rows: Int, cellWidth: Int, cellHeight: Int) {
        lock.lock(); let pane = panes[blockID]; lock.unlock()
        pane?.resize(cols: cols, rows: rows, cellWidth: cellWidth, cellHeight: cellHeight)
    }

    /// The panel is visible: take every shown block so our sizes apply. Hidden: give them back.
    public func setActive(_ value: Bool) {
        lock.lock(); active = value; let all = Array(panes.values); lock.unlock()
        all.forEach { $0.setActive(value) }
    }

    func paneConnection() -> (control: ControlClient, sessionID: String, socketPath: String)? {
        lock.lock(); defer { lock.unlock() }
        guard attached, let c = control, c.isConnected, let sid = sessionID else { return nil }
        return (c, sid, socketPath)
    }

    func paneIsActive() -> Bool { lock.lock(); defer { lock.unlock() }; return active }

    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    private func runForever() {
        var attempt = 0
        while !isStopped {
            delegate?.sessionStateChanged(.connecting)
            do {
                try serve()
                attempt = 0
            } catch ControlError.unsupportedRevision(let server) {
                delegate?.sessionStateChanged(.incompatible("Rex API revision \(server) is not supported (expected \(supportedAPIRevision))"))
                attempt = 10
            } catch {
                if !isStopped { delegate?.sessionStateChanged(.disconnected(Self.describe(error))) }
            }
            lock.lock()
            control = nil; sessionID = nil; attached = false
            lock.unlock()
            if isStopped { break }
            attempt += 1
            let delay = min(0.5 * Double(attempt), 3.0)
            _ = wake.wait(timeout: .now() + delay)
        }
    }

    private static func describe(_ error: Error) -> String {
        switch error {
        case WebSocketError.connectFailed: return "Rex server is not reachable"
        case WebSocketError.closed: return "connection to Rex was closed"
        case ControlError.rejected(_, let message): return message
        case TunnelError.failed(let why): return "remote host: \(why)"
        case ControlError.timeout(let method): return "Rex did not answer \(method)"
        default: return "connection failed"
        }
    }

    private func call(_ client: ControlClient, _ method: String, _ payload: JSON = [:]) throws -> JSON {
        let box = ResultBox()
        client.call(method, payload) { box.fulfil($0) }
        return try box.wait(timeout: 10)
    }

    /// One full connection: control, session, block, then the data stream until anything breaks.
    private func serve() throws {
        lock.lock(); let host = forcedHost; lock.unlock()
        var path = settings.socketPath
        if let host {
            do { path = try HostTunnels.shared.socketPath(for: host.destination) } catch {
                // Remote gone: fall back to the local server instead of staying stuck.
                lock.lock()
                if mayFallBack { forcedHost = nil; forcedSessionID = nil }
                lock.unlock()
                throw error
            }
        }
        lock.lock(); socketPath = path; currentHost = host; lock.unlock()
        let client = ControlClient(socketPath: path, clientName: "Rex Float")
        let closed = DispatchSemaphore(value: 0)
        client.onClose = { [weak self] _ in
            guard let self else { closed.signal(); return }
            self.lock.lock(); self.attached = false; let all = Array(self.panes.values); self.lock.unlock()
            all.forEach { $0.interrupt() }
            closed.signal()
        }
        client.onEvent = { [weak self] event in self?.handleEvent(event) }
        do { _ = try client.connect() } catch {
            // A stale tunnel (its far end gone) never recovers by itself: open a new one next time.
            if let host { HostTunnels.shared.reset(host.destination); HostTunnels.shared.reportFailure(host.destination) }
            throw error
        }
        if let host { HostTunnels.shared.reportSuccess(host.destination) }
        lock.lock(); control = client; lock.unlock()
        defer { client.close() }

        let (sid, label) = try resolveSession(client)
        lock.lock(); sessionID = sid; lock.unlock()
        onSessionResolved?(sid, label, host)
        let reply = try call(client, "session.attach", ["session_id": sid])
        let attachedView = reply["view"] as? JSON ?? [:]
        lock.lock()
        lastView = attachedView
        pendingEdits = []
        titles = [:]; foreground = [:]; shells = [:]; cwds = [:]; status = [:]; knownBlocks = []
        attached = true
        let focus = pendingFocusBlock
        pendingFocusBlock = nil
        let all = Array(panes.values)
        lock.unlock()
        all.forEach { $0.interrupt() }  // wake panes waiting for a connection
        delegate?.sessionStateChanged(.connected(sessionLabel: label))
        publishModel()
        fetchBlockMetadata(client, view: attachedView)
        if let focus { focusBlock(focus) }

        while !isStopped && client.isConnected {
            _ = closed.wait(timeout: .now() + 1)
        }
        if isStopped { return }
        throw WebSocketError.closed
    }

    /// A control connection to the local server only, for things that belong to this Mac whatever session is shown:
    /// the session list, the host list, creating local sessions, adding hosts. Opened on first use.
    private var localDirectory: ControlClient?
    private func localControl() -> ControlClient? {
        lock.lock()
        if let c = localDirectory, c.isConnected { lock.unlock(); return c }
        lock.unlock()
        let client = ControlClient(socketPath: settings.socketPath, clientName: "Rex Float")
        guard (try? client.connect()) != nil else { return nil }
        lock.lock(); localDirectory = client; lock.unlock()
        return client
    }

    private func currentControl() -> ControlClient? { lock.lock(); defer { lock.unlock() }; return control }
    private func currentSession() -> String? { lock.lock(); defer { lock.unlock() }; return sessionID }

    private func resolveSession(_ client: ControlClient) throws -> (id: String, label: String) {
        let reply = try call(client, "session.list")
        let sessions = (reply["sessions"] as? [JSON] ?? []).compactMap { item -> (String, String)? in
            guard let id = item["session_id"] as? String, let label = item["label"] as? String else { return nil }
            return (id, label)
        }
        lock.lock(); let forced = forcedSessionID; lock.unlock()
        if let forced, let match = sessions.first(where: { $0.0 == forced }) { return match }
        lock.lock(); let remote = forcedHost != nil; lock.unlock()
        if remote {
            // The remote session is gone: go back to the local default rather than create one there.
            lock.lock()
            let fallBack = mayFallBack
            if fallBack { forcedHost = nil; forcedSessionID = nil }
            lock.unlock()
            if fallBack { throw WebSocketError.closed }
            throw ControlError.rejected(code: "session_not_found", message: "the session was closed")
        }
        if let wanted = settings.sessionLabel, !wanted.isEmpty {
            if let match = sessions.first(where: { $0.1 == wanted }) { return match }
            return (try createSession(client, label: wanted), wanted)
        }
        if let id = settings.preferredSessionID, let match = sessions.first(where: { $0.0 == id }) { return match }
        // Nothing chosen yet: the newest session is the likeliest one in use.
        if let last = sessions.last { return last }
        return (try createSession(client, label: "rex-float"), "rex-float")
    }

    private func createSession(_ client: ControlClient, label: String) throws -> String {
        let reply = try call(client, "session.create", [
            "label": label,
            "initial_windows": [["layout": ["block": ["flavor": "com.superlogical.terminal.shell"]]]],
        ])
        guard let id = reply["session_id"] as? String else { throw ControlError.invalidResponse }
        return id
    }

    /// The active window's focused block, or the first terminal block of the first window.
    static func focusedTerminalBlock(in view: JSON?) -> String? {
        guard let view, let windows = view["windows"] as? [JSON] else { return nil }
        func terminalBlocks(_ window: JSON) -> [String: Bool] {
            var found: [String: Bool] = [:]
            for layer in window["layers"] as? [JSON] ?? [] {
                for block in layer["blocks"] as? [JSON] ?? [] {
                    if let id = block["block_id"] as? String {
                        found[id] = (block["creator_name"] as? String) == "com.superlogical.terminal"
                    }
                }
            }
            return found
        }
        let activeID = view["active_window_id"] as? String
        let ordered = windows.sorted { ($0["window_id"] as? String == activeID ? 0 : 1) < ($1["window_id"] as? String == activeID ? 0 : 1) }
        for window in ordered {
            let blocks = terminalBlocks(window)
            if let focused = window["focused_block_id"] as? String, blocks[focused] == true { return focused }
            if let any = blocks.first(where: { $0.value })?.key { return any }
        }
        return nil
    }

    private func handleEvent(_ event: JSON) {
        guard event["type"] as? String == "session_event",
              let payload = event["payload"] as? JSON,
              payload["session_id"] as? String == currentSession(),
              let inner = payload["event"] as? JSON else { return }
        let body = inner["payload"] as? JSON ?? [:]
        switch inner["type"] as? String {
        case "session_view_changed", "session_label_changed", "active_window_changed",
             "window_created", "window_closed", "block_closed":
            refreshView()
        case "block_event":
            handleBlockEvent(body)
        default:
            break
        }
    }

    private func handleBlockEvent(_ event: JSON) {
        guard let block = event["block_id"] as? String, let name = event["name"] as? String else { return }
        let body = event["payload"] as? JSON ?? [:]
        lock.lock()
        switch name {
        case "title_changed":
            let owner = (body["owner"] as? JSON)?["name"] as? String
            if let title = (body["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty,
               !ViewModelBuilder.isShell(owner) { titles[block] = title } else { titles[block] = nil }
        case "pwd_changed":
            if let pwd = body["pwd"] as? String, !pwd.isEmpty {
                cwds[block] = pwd.hasPrefix("file:") ? (URL(string: pwd)?.path ?? pwd) : pwd
            }
        case "process_changed":
            if let fg = body["foreground"] as? JSON {
                let argv0 = (fg["argv0"] as? String)?.split(separator: "/").last.map(String.init)
                let name = (argv0 ?? fg["name"] as? String)?.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
                let isShell = ViewModelBuilder.isShell(name)
                foreground[block] = (name?.isEmpty == false && !isShell) ? name : nil
                shells[block] = (name?.isEmpty == false && isShell) ? name : nil
                if let cwd = (fg["cwd"] as? String) ?? (body["cwd"] as? String), !cwd.isEmpty, cwds[block] == nil { cwds[block] = cwd }
            } else { foreground[block] = nil }
        case "program_status_changed":
            let id = body["id"] as? String ?? ""
            if let record = body["record"] as? JSON {
                status[block, default: [:]][id] = Activity(state: record["state"] as? String ?? "idle")
            } else { status[block]?[id] = nil }
        case "program_status_removed":
            for id in body["ids"] as? [String] ?? [] { status[block]?[id] = nil }
        default:
            lock.unlock(); return
        }
        lock.unlock()
        publishModel()
    }

    /// Titles, foreground program and status of every block, so tabs are right before any event arrives.
    private func fetchBlockMetadata(_ client: ControlClient, view: JSON) {
        guard let sid = currentSession() else { return }
        for window in view["windows"] as? [JSON] ?? [] {
            for layer in window["layers"] as? [JSON] ?? [] {
                for block in layer["blocks"] as? [JSON] ?? [] {
                    guard let id = block["block_id"] as? String,
                          block["creator_name"] as? String == "com.superlogical.terminal" else { continue }
                    lock.lock(); let isNew = knownBlocks.insert(id).inserted; lock.unlock()
                    if !isNew { continue }
                    let target: JSON = ["session_id": sid, "block_id": id, "args": JSON()]
                    client.call("com.superlogical.terminal.title", target) { [weak self] result in
                        guard let self, case .success(let body) = result else { return }
                        let owner = (body["owner"] as? JSON)?["name"] as? String
                        if let title = (body["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !title.isEmpty, !ViewModelBuilder.isShell(owner) {
                            self.lock.lock(); self.titles[id] = title; self.lock.unlock()
                            self.publishModel()
                        }
                    }
                    client.call("com.superlogical.terminal.process", target) { [weak self] result in
                        guard let self, case .success(let body) = result, let fg = body["foreground"] as? JSON else { return }
                        let argv0 = (fg["argv0"] as? String)?.split(separator: "/").last.map(String.init)
                        let name = (argv0 ?? fg["name"] as? String)?.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
                        self.lock.lock()
                        if let name, !name.isEmpty {
                            if ViewModelBuilder.isShell(name) { self.shells[id] = name } else { self.foreground[id] = name }
                        }
                        if let cwd = (fg["cwd"] as? String) ?? (body["cwd"] as? String), !cwd.isEmpty { self.cwds[id] = cwd }
                        self.lock.unlock()
                        self.publishModel()
                    }
                    client.call("com.superlogical.terminal.program_status", target) { [weak self] result in
                        guard let self, case .success(let body) = result else { return }
                        var states: [String: Activity] = [:]
                        for record in body["records"] as? [JSON] ?? [] {
                            states[record["id"] as? String ?? ""] = Activity(state: record["state"] as? String ?? "idle")
                        }
                        self.lock.lock(); self.status[id] = states; self.lock.unlock()
                        self.publishModel()
                    }
                }
            }
        }
    }

    private func publishModel() {
        lock.lock()
        let view = lastView
        let model = view.map { ViewModelBuilder.build(view: $0, titles: titles, foreground: foreground, cwds: cwds, shells: shells, status: status) }
            .map { var m = $0; m.hostLabel = currentHost?.label; m.hostID = currentHost?.id; return m }
        lock.unlock()
        if let model { delegate?.sessionModelChanged(model) }
    }

    /// Reads the view again. Bursts of events (a closed window sends four) collapse into one read after the current one.
    private func refreshView() {
        lock.lock()
        if refreshing { refreshAgain = true; lock.unlock(); return }
        refreshing = true
        lock.unlock()
        guard let c = currentControl(), let sid = currentSession() else {
            lock.lock(); refreshing = false; lock.unlock(); return
        }
        c.call("session.view", ["session_id": sid]) { [weak self] result in
            guard let self else { return }
            if case .success(let view) = result { self.adopt(view: view, client: c) }
            self.lock.lock()
            self.refreshing = false
            let again = self.refreshAgain
            self.refreshAgain = false
            self.lock.unlock()
            if again { self.refreshView() }
        }
    }

    private func adopt(view: JSON, client c: ControlClient) {
        lock.lock()
        // Events can overtake each other: never step back to an older view.
        let newer = (view["revision"] as? Int ?? 0) >= (lastView?["revision"] as? Int ?? 0)
        if newer { lastView = withPendingEdits(view) }
        lock.unlock()
        guard newer else { return }
        publishModel()
        fetchBlockMetadata(c, view: view)
    }

    /// Shows the result of a tab action at once; the server's answer then confirms or corrects it.
    /// `confirmed` nil: shown until the next view from the server (a split drag sends many in a row).
    private func applyLocally(_ change: @escaping (inout JSON, inout [JSON]) -> Void,
                              confirmed: ((JSON) -> Bool)? = nil, kind: String? = nil) {
        lock.lock()
        guard var view = lastView else { lock.unlock(); return }
        var windows = view["windows"] as? [JSON] ?? []
        change(&view, &windows)
        view["windows"] = windows
        lastView = view
        let timeout = 1.5
        if let confirmed {
            if let kind { pendingEdits.removeAll { $0.kind == kind } }
            pendingEdits.append(PendingEdit(change: change, confirmed: confirmed, until: Date().addingTimeInterval(timeout), kind: kind))
        }
        lock.unlock()
        publishModel()
        guard confirmed != nil else { return }
        // Refused or lost: after the timeout the server's view is shown as it is.
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout + 0.1) { [weak self] in self?.refreshView() }
    }

    /// The server's view with the still unconfirmed local changes on top. Call with the lock held.
    private func withPendingEdits(_ view: JSON) -> JSON {
        let now = Date()
        pendingEdits.removeAll { $0.until < now || $0.confirmed(view) }
        guard !pendingEdits.isEmpty else { return view }
        var view = view
        var windows = view["windows"] as? [JSON] ?? []
        for edit in pendingEdits { edit.change(&view, &windows) }
        view["windows"] = windows
        return view
    }

    // MARK: Actions (F9–F12)

    private func act(_ method: String, _ extra: JSON = [:]) {
        guard let c = currentControl(), let sid = currentSession() else { return }
        var payload = extra
        payload["session_id"] = sid
        c.call(method, payload)
    }

    /// Destroys the shown session on its server (after its last tab closed). The controller should be stopped next.
    public func destroySession() async {
        guard let c = currentControl(), let sid = currentSession() else { return }
        _ = try? await c.request("session.destroy", ["session_id": sid])
    }

    /// Brings back what this client closed last (a pane or a tab), if Rex still holds it (about a minute).
    public func undoClose() {
        currentControl()?.call("client.undo_close", [:])
    }

    /// The Rex version of the connected server and the API revision it agreed to, nil when not connected.
    public func serverVersion() async -> (rex: String, apiRevision: Int)? {
        guard let c = currentControl(), let reply = try? await c.request("server.version", [:]),
              let version = reply["rex_version"] as? String else { return nil }
        return (version, c.welcome?.apiRevision ?? 0)
    }

    public func newTab(near blockID: String? = nil) {
        act("session.new_window", ["layout": shellLayout(near: blockID), "focus": true])
    }
    public func closeTab(_ windowID: String) {
        applyLocally({ view, windows in
            guard let index = windows.firstIndex(where: { $0["window_id"] as? String == windowID }) else { return }
            windows.remove(at: index)
            if view["active_window_id"] as? String == windowID {
                let next = windows.indices.contains(index) ? index : index - 1
                view["active_window_id"] = windows.indices.contains(next) ? windows[next]["window_id"] : nil
            }
        }, confirmed: { view in
            !(view["windows"] as? [JSON] ?? []).contains { $0["window_id"] as? String == windowID }
        })
        act("session.close_window", ["window_id": windowID, "undoable": true])
    }
    public func focusTab(_ windowID: String) {
        applyLocally({ view, windows in
            if windows.contains(where: { $0["window_id"] as? String == windowID }) { view["active_window_id"] = windowID }
        }, confirmed: { $0["active_window_id"] as? String == windowID }, kind: "focus")
        act("session.focus_window", ["window_id": windowID])
    }
    /// Reorders tabs: `windowID` goes just before `beforeWindowID`, or to the end.
    public func moveTab(_ windowID: String, before beforeWindowID: String?) {
        let move: (inout JSON, inout [JSON]) -> Void = { _, windows in
            guard let from = windows.firstIndex(where: { $0["window_id"] as? String == windowID }) else { return }
            let window = windows.remove(at: from)
            let to = beforeWindowID.flatMap { id in windows.firstIndex(where: { $0["window_id"] as? String == id }) } ?? windows.count
            windows.insert(window, at: to)
        }
        applyLocally(move, confirmed: { view in
            // Confirmed when moving again would change nothing: the server already has this order.
            let ids = (view["windows"] as? [JSON] ?? []).compactMap { $0["window_id"] as? String }
            var dummy = view, windows = view["windows"] as? [JSON] ?? []
            move(&dummy, &windows)
            return windows.compactMap { $0["window_id"] as? String } == ids
        })
        var args: JSON = ["window_id": windowID]
        if let beforeWindowID { args["before_window_id"] = beforeWindowID }
        act("session.move_window", args)
    }
    public func focusNextTab() { act("session.focus_next_window", ["wrap": true]) }
    public func focusPreviousTab() { act("session.focus_previous_window", ["wrap": true]) }
    public func renameTab(_ windowID: String, to label: String) {
        act("session.set_window_label", ["window_id": windowID, "label": label])
    }

    // MARK: Panes and splits (F13, F14)

    public enum SplitDirection: String, Sendable { case right, down }

    /// Splits `blockID` (Rex's ⌘D / ⌘⇧D) and focuses the new shell.
    /// A new shell starts where `blockID`'s shell is, like in Rex.app.
    private func shellLayout(near blockID: String?) -> JSON {
        lock.lock(); let cwd = blockID.flatMap { cwds[$0] }; lock.unlock()
        var block: JSON = ["flavor": "com.superlogical.terminal.shell"]
        if let cwd { block["options"] = ["cwd": cwd] }
        return ["block": block]
    }

    /// The shown session is on a remote host (its files are not on this Mac).
    public var isRemote: Bool { lock.lock(); defer { lock.unlock() }; return currentHost != nil }

    /// A file path from a link (`/x`, `./x`, `~/x`, `dir/x`, `file:///x`, optionally `:line[:col]`),
    /// or nil for a URL of any other scheme.
    public static func linkedFile(_ text: String) -> (path: String, line: Int?)? {
        var target = text
        if let colon = target.firstIndex(of: ":"),
           target[..<colon].range(of: "^[A-Za-z][A-Za-z0-9+.-]*$", options: .regularExpression) != nil,
           target[colon...].hasPrefix("://")
            || ["file", "mailto", "tel", "magnet", "news", "ssh"].contains(target[..<colon].lowercased()) {
            guard target.lowercased().hasPrefix("file:"), let url = URL(string: target), !url.path.isEmpty else { return nil }
            target = url.path
        }
        var line: Int?
        if let r = target.range(of: ":([0-9]+)(:[0-9]+)?$", options: .regularExpression) {
            line = Int(target[r].dropFirst().split(separator: ":").first ?? "")
            target = String(target[..<r.lowerBound])
        }
        return target.isEmpty ? nil : (target, line)
    }

    /// Opens a file of the session's machine in `less`, in a new pane right of `blockID`, in that pane's
    /// directory (so relative paths work). The pane closes when less quits.
    public func openFile(_ path: String, line: Int?, beside blockID: String) {
        lock.lock(); let cwd = cwds[blockID]; lock.unlock()
        // The path and line reach sh as arguments, never as script text; sh only expands a leading ~/.
        let script = #"p=$1; case $p in "~/"*) p=$HOME/${p#"~/"};; esac; if [ -n "$2" ]; then exec less "+$2" -- "$p"; else exec less -- "$p"; fi"#
        var options: JSON = ["shell": "none", "command": ["/bin/sh", "-c", script, "sh", path, line.map(String.init) ?? ""]]
        if let cwd { options["cwd"] = cwd }
        act("session.new_split", [
            "anchor_id": blockID,
            "direction": "horizontal",
            "side": "after",
            "layout": ["block": ["flavor": "com.superlogical.terminal.shell", "options": options]],
            "focus": true,
        ])
    }

    /// Sends files dropped on a pane to the pane's machine (`upload_begin`, one stream per file, in
    /// one batch); once all have arrived the terminal types their paths, as a local drop would.
    /// `done` runs on the main queue with nil, or a short reason when nothing was typed.
    public func upload(_ files: [URL], to blockID: String, done: @escaping @Sendable (String?) -> Void) {
        let thread = Thread {
            let failure = self.runUpload(files, to: blockID)
            DispatchQueue.main.async { done(failure) }
        }
        thread.name = "rexfloat.upload"
        thread.start()
    }

    private func runUpload(_ files: [URL], to blockID: String) -> String? {
        guard !files.isEmpty else { return nil }
        guard let conn = paneConnection() else { return "not connected" }
        let batch = files.count > 1 ? UUID().uuidString.lowercased() : nil
        var streams: [ByteUpload] = []
        do {
            for (index, url) in files.enumerated() {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                let size = Int(try handle.seekToEnd())
                try handle.seek(toOffset: 0)
                var args: JSON = ["ref": "upload:" + UUID().uuidString.lowercased(),
                                  "name": url.lastPathComponent, "size": size]
                if let batch { args["batch"] = batch; args["index"] = index; args["count"] = files.count }
                let box = ResultBox()
                conn.control.call("com.superlogical.terminal.upload_begin",
                                  ["session_id": conn.sessionID, "block_id": blockID, "args": args]) { box.fulfil($0) }
                let reply = try box.wait(timeout: 15)
                guard let text = reply["ticket"] as? String,
                      let ticket = TerminalDataStream.decodeTicket(text) else { throw ControlError.invalidResponse }
                let stream = try ByteUpload(socketPath: conn.socketPath, ticket: ticket)
                streams.append(stream)
                try stream.send(handle, size: size)
            }
        } catch {
            streams.forEach { $0.cancel() }
            switch error {
            case ControlError.rejected(let code, _) where code == "too_large": return "too large for the server"
            case ControlError.rejected(let code, _) where code == "method_not_found": return "this Rex server can't receive files"
            case ControlError.rejected(let code, _): return code
            case is CocoaError: return "couldn't read the file"
            default: return "connection failed"
            }
        }
        // A batch's streams all end once its last file is in and the paths are typed.
        for stream in streams where !stream.waitForOK(timeout: 120) {
            streams.forEach { $0.cancel() }
            return "the server refused it"
        }
        return nil
    }

    public func split(_ blockID: String, _ direction: SplitDirection) {
        act("session.new_split", [
            "anchor_id": blockID,
            "direction": direction == .right ? "horizontal" : "vertical",
            "side": "after",
            "layout": shellLayout(near: blockID),
            "focus": true,
        ])
    }

    /// Closes one pane; the last pane of a tab closes the tab (server rule).
    public func closeBlock(_ blockID: String) {
        applyLocally({ view, windows in
            guard let w = windows.firstIndex(where: { Self.blockIDs(in: $0).contains(blockID) }) else { return }
            if Self.blockIDs(in: windows[w]).count > 1 {
                windows[w] = Self.removing(blockID, from: windows[w])
            } else {
                let closedID = windows[w]["window_id"] as? String
                windows.remove(at: w)
                if view["active_window_id"] as? String == closedID {
                    let next = windows.indices.contains(w) ? w : w - 1
                    view["active_window_id"] = windows.indices.contains(next) ? windows[next]["window_id"] : nil
                }
            }
        }, confirmed: { view in
            !(view["windows"] as? [JSON] ?? []).contains { Self.blockIDs(in: $0).contains(blockID) }
        })
        act("block.close", ["block_id": blockID, "undoable": true])
    }

    public func toggleZoom(_ blockID: String) {
        act("session.zoom_block", ["block_id": blockID])
    }

    /// Focus follows a click at once; the server confirms.
    public func focusBlock(_ blockID: String) {
        applyLocally({ view, windows in
            guard let w = windows.firstIndex(where: { Self.blockIDs(in: $0).contains(blockID) }) else { return }
            windows[w]["focused_block_id"] = blockID
            view["active_window_id"] = windows[w]["window_id"]
        }, confirmed: { view in
            let windows = view["windows"] as? [JSON] ?? []
            guard let window = windows.first(where: { Self.blockIDs(in: $0).contains(blockID) }) else { return true }
            return window["focused_block_id"] as? String == blockID && view["active_window_id"] as? String == window["window_id"] as? String
        }, kind: "focus")
        act("session.focus_block", ["block_id": blockID])
    }

    public func focusDirection(_ direction: String) { act("session.focus_direction", ["direction": direction]) }
    public func focusNextPane() { act("session.focus_next_pane") }
    public func focusPreviousPane() { act("session.focus_previous_pane") }

    /// Drag of a split border: shown at once, sent to the server.
    public func resizeSplit(_ split: SplitInfo, ratio: Double) {
        let clamped = min(max(ratio, 0.05), 0.95)
        applyLocally { _, windows in
            for w in windows.indices {
                guard var layers = windows[w]["layers"] as? [JSON] else { continue }
                for l in layers.indices {
                    if let layout = layers[l]["layout"] as? JSON {
                        layers[l]["layout"] = Self.settingRatio(clamped, of: split.splitID, in: layout)
                    }
                }
                windows[w]["layers"] = layers
            }
        }
        act("session.resize_pane", [
            "direction": split.direction == .horizontal ? "horizontal" : "vertical",
            "before_block_id": split.beforeBlockID, "after_block_id": split.afterBlockID, "ratio": clamped,
        ])
    }

    static func blockIDs(in window: JSON) -> [String] {
        (window["layers"] as? [JSON] ?? []).flatMap { ($0["blocks"] as? [JSON] ?? []).compactMap { $0["block_id"] as? String } }
    }

    /// The window without one block: its split collapses into the sibling.
    static func removing(_ blockID: String, from window: JSON) -> JSON {
        var window = window
        func prune(_ node: JSON) -> JSON? {
            if node["block_id"] as? String == blockID { return nil }
            guard var split = node["split"] as? JSON else { return node }
            let before = (split["before"] as? JSON).flatMap(prune)
            let after = (split["after"] as? JSON).flatMap(prune)
            guard let b = before else { return after }
            guard let a = after else { return b }
            split["before"] = b; split["after"] = a
            var copy = node; copy["split"] = split
            return copy
        }
        var layers = window["layers"] as? [JSON] ?? []
        for l in layers.indices {
            if let layout = layers[l]["layout"] as? JSON { layers[l]["layout"] = prune(layout) ?? NSNull() }
            layers[l]["blocks"] = (layers[l]["blocks"] as? [JSON] ?? []).filter { $0["block_id"] as? String != blockID }
        }
        window["layers"] = layers
        if window["focused_block_id"] as? String == blockID {
            window["focused_block_id"] = Self.blockIDs(in: window).first
        }
        if window["zoomed_block_id"] as? String == blockID { window["zoomed_block_id"] = nil }
        if window["tiled_zoomed_block_id"] as? String == blockID { window["tiled_zoomed_block_id"] = nil }
        return window
    }

    static func settingRatio(_ ratio: Double, of splitID: String, in node: JSON) -> JSON {
        guard var split = node["split"] as? JSON else { return node }
        if split["split_id"] as? String == splitID { split["ratio"] = ratio }
        if let b = split["before"] as? JSON { split["before"] = settingRatio(ratio, of: splitID, in: b) }
        if let a = split["after"] as? JSON { split["after"] = settingRatio(ratio, of: splitID, in: a) }
        var copy = node; copy["split"] = split
        return copy
    }

    /// Local sessions first, then each remote host as its tunnel comes up (`onGroup` may be called from any thread).
    public func listSessions(onGroup: @escaping @Sendable (HostGroup) -> Void) async {
        guard let local = localControl(),
              let reply = try? await local.request("session.list") else { return }
        func summaries(_ reply: JSON, host: RemoteHost?) -> [SessionSummary] {
            (reply["sessions"] as? [JSON] ?? []).compactMap {
                guard let id = $0["session_id"] as? String, let label = $0["label"] as? String else { return nil }
                return SessionSummary(id: id, label: label, host: host)
            }
        }
        onGroup(HostGroup(host: nil, sessions: summaries(reply, host: nil), error: nil))
        let hosts = HostOrder.shared.sorted(Self.remoteHosts(await Self.rawHosts(local)), id: \.id)
        for host in hosts { onGroup(HostGroup(host: host, sessions: [], error: nil, loading: true)) }
        await withTaskGroup(of: Void.self) { group in
            for host in hosts {
                group.addTask {
                    let result: HostGroup = await withCheckedContinuation { cont in
                        DispatchQueue.global().async {
                            for attempt in 0..<2 {
                                do {
                                    let path = try HostTunnels.shared.socketPath(for: host.destination)
                                    let client = ControlClient(socketPath: path, clientName: "Rex Float")
                                    _ = try client.connect()
                                    defer { client.close() }
                                    let box = ResultBox()
                                    client.call("session.list", [:]) { box.fulfil($0) }
                                    let reply = try box.wait(timeout: 10)
                                    cont.resume(returning: HostGroup(host: host, sessions: summaries(reply, host: host), error: nil))
                                    return
                                } catch {
                                    // The tunnel may be stale (its far end gone): the second try opens a new one.
                                    HostTunnels.shared.reset(host.destination)
                                    if attempt == 1 {
                                        let reason = (error as? TunnelError)?.description ?? "Rex on the host did not answer"
                                        cont.resume(returning: HostGroup(host: host, sessions: [], error: reason))
                                    }
                                }
                            }
                        }
                    }
                    onGroup(result)
                }
            }
        }
    }

    // MARK: Activity (programs that reported a status, in every session)

    static let activityLoads = ActivityLoads()

    /// Loads under way (by host id, "" for this Mac) and the kept remote connections.
    final class ActivityLoads: @unchecked Sendable {
        private let lock = NSLock()
        private var running: Set<String> = []
        private var clients: [String: ControlClient] = [:]
        func begin(_ id: String) -> Bool { lock.lock(); defer { lock.unlock() }; return running.insert(id).inserted }
        func end(_ id: String) { lock.lock(); running.remove(id); lock.unlock() }
        func client(_ id: String) -> ControlClient? {
            lock.lock(); defer { lock.unlock() }
            guard let c = clients[id] else { return nil }
            if c.isConnected { return c }
            clients[id] = nil
            return nil
        }
        func keep(_ client: ControlClient, for id: String) { lock.lock(); clients[id]?.close(); clients[id] = client; lock.unlock() }
    }

    /// Calls `onItems` with the local server's items first, then each remote host's.
    /// A host still answering the previous load is skipped (a slow link must not pile loads up), and each
    /// remote host keeps one connection between loads, since connecting through the tunnel costs seconds.
    public func listActivity(onItems: @escaping @Sendable (RemoteHost?, [ActivityItem]) -> Void) async {
        guard let local = localControl() else { return }
        if Self.activityLoads.begin("") {
            onItems(nil, await Self.activity(on: local, host: nil))
            Self.activityLoads.end("")
        }
        let hosts = HostOrder.shared.sorted(Self.remoteHosts(await Self.rawHosts(local)), id: \.id)
        await withTaskGroup(of: Void.self) { group in
            for host in hosts where Self.activityLoads.begin(host.id) {
                group.addTask {
                    defer { Self.activityLoads.end(host.id) }
                    if let client = Self.activityLoads.client(host.id) {
                        onItems(host, await Self.activity(on: client, host: host, attach: false))
                        return
                    }
                    let client: ControlClient? = await withCheckedContinuation { cont in
                        DispatchQueue.global().async {
                            guard let path = try? HostTunnels.shared.socketPath(for: host.destination) else { cont.resume(returning: nil); return }
                            let c = ControlClient(socketPath: path, clientName: "Rex Float")
                            cont.resume(returning: (try? c.connect()) != nil ? c : nil)
                        }
                    }
                    guard let client else { return }
                    Self.activityLoads.keep(client, for: host.id)
                    onItems(host, await Self.activity(on: client, host: host))
                }
            }
        }
    }

    static let timestamp: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()

    static func activity(on client: ControlClient, host: RemoteHost?, attach: Bool = true) async -> [ActivityItem] {
        // Reading another session's blocks needs the connection to see every session (without joining any).
        if attach { _ = try? await client.request("session.attach_all", ["event_scope": "session"]) }
        guard let list = try? await client.request("session.list") else { return [] }
        let sessions: [(id: String, label: String)] = (list["sessions"] as? [JSON] ?? []).compactMap { session in
            (session["session_id"] as? String).map { ($0, session["label"] as? String ?? "") }
        }
        // Every request goes out at once: over an ssh tunnel one round trip each, in turn, took seconds.
        return await withTaskGroup(of: [ActivityItem].self) { group in
            for session in sessions {
                group.addTask {
                    guard let blocks = try? await client.request("session.list_blocks", ["session_id": session.id]) else { return [] }
                    return await withTaskGroup(of: ActivityItem?.self) { inner in
                        for block in blocks["blocks"] as? [JSON] ?? [] {
                            guard let bid = block["block_id"] as? String, block["placement"] as? String == "placed",
                                  (block["creator_name"] as? String ?? "com.superlogical.terminal") == "com.superlogical.terminal" else { continue }
                            inner.addTask { await activityItem(client, host: host, session: session, block: bid) }
                        }
                        var items: [ActivityItem] = []
                        for await item in inner { if let item { items.append(item) } }
                        return items
                    }
                }
            }
            var items: [ActivityItem] = []
            for await part in group { items += part }
            return items
        }
    }

    private static func activityItem(_ client: ControlClient, host: RemoteHost?, session: (id: String, label: String),
                                     block bid: String) async -> ActivityItem? {
        let target: JSON = ["session_id": session.id, "block_id": bid, "args": JSON()]
        // The title is asked together with the status; it is used only when the block has one.
        async let titleReply = try? client.request("com.superlogical.terminal.title", target)
        guard let status = try? await client.request("com.superlogical.terminal.program_status", target) else { return nil }
        let records = (status["records"] as? [JSON] ?? []).filter { Activity(state: $0["state"] as? String ?? "idle") != .idle }
        guard let top = records.max(by: { Activity(state: $0["state"] as? String ?? "") < Activity(state: $1["state"] as? String ?? "") }) else {
            _ = await titleReply
            return nil
        }
        var title: String?
        if let reply = await titleReply,
           let t = (reply["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty,
           !ViewModelBuilder.isShell((reply["owner"] as? JSON)?["name"] as? String) { title = t }
        let app = (top["effective_app"] as? String) ?? (top["app"] as? String)
        let stamp = (top["updated_at"] as? String).flatMap {
            timestamp.date(from: $0) ?? ISO8601DateFormatter().date(from: $0)
        }
        return ActivityItem(sessionID: session.id, sessionLabel: session.label, host: host, blockID: bid,
                            state: Activity(state: top["state"] as? String ?? "idle"),
                            title: title ?? (top["title"] as? String) ?? app ?? session.label,
                            app: app, updatedAt: stamp)
    }

    /// Shows another session, local or on a remote host (reconnects; a remote goes through its ssh tunnel).
    public func switchSession(id: String, host: RemoteHost? = nil, focusBlock: String? = nil) {
        lock.lock()
        pendingFocusBlock = focusBlock
        mayFallBack = false
        forcedSessionID = id
        forcedHost = host
        let c = control
        lock.unlock()
        c?.close()
        wake.signal()
    }

    private static func rawHosts(_ client: ControlClient) async -> [JSON] {
        (try? await client.request("hosts.list"))?["hosts"] as? [JSON] ?? []
    }

    private static func remoteHosts(_ raw: [JSON]) -> [RemoteHost] {
        raw.compactMap { h in
            guard let id = h["id"] as? String, let label = h["label"] as? String,
                  let endpoint = (h["endpoints"] as? [String])?.first else { return nil }
            return RemoteHost(id: id, label: label, destination: endpoint)
        }
    }

    // MARK: Host list management (Settings)

    /// Rex's host list in the user's order; nil when the local server does not answer.
    public func hostRecords() async -> [HostRecord]? {
        guard let local = localControl(), let reply = try? await local.request("hosts.list") else { return nil }
        let records = (reply["hosts"] as? [JSON] ?? []).compactMap { h -> HostRecord? in
            guard let id = h["id"] as? String, let label = h["label"] as? String else { return nil }
            return HostRecord(id: id, label: label, endpoint: (h["endpoints"] as? [String])?.first ?? "",
                              source: h["source"] as? String)
        }
        return HostOrder.shared.sorted(records, id: \.id)
    }

    /// Renames a host or changes its address. Keeps every other field of the stored host, as Rex asks
    /// of clients. Returns nil on success, else why it failed.
    public func editHost(id: String, label: String, endpoint: String) async -> String? {
        guard let local = localControl() else { return "The local Rex server did not answer." }
        guard var host = await Self.rawHosts(local).first(where: { $0["id"] as? String == id }) else {
            return "That host is no longer in the list."
        }
        let label = label.trimmingCharacters(in: .whitespaces)
        var endpoint = endpoint.trimmingCharacters(in: .whitespaces)
        guard !label.isEmpty, label.count <= 64 else { return "A name needs 1 to 64 characters." }
        guard !endpoint.isEmpty, !endpoint.contains(" ") else { return "Type an address such as user@host." }
        if !endpoint.contains("://") { endpoint = "ssh://" + endpoint }
        let previous = (host["endpoints"] as? [String])?.first
        var endpoints = host["endpoints"] as? [String] ?? []
        if endpoints.isEmpty { endpoints = [endpoint] } else { endpoints[0] = endpoint }
        host["label"] = label
        host["endpoints"] = endpoints
        host["updated_at"] = nil
        host["source"] = nil
        do {
            _ = try await local.request("hosts.put", ["host": host])
        } catch ControlError.rejected(_, let message) {
            return "Rex refused the change: \(message)"
        } catch {
            return "Rex did not answer."
        }
        if let previous, previous != endpoint { HostTunnels.shared.reset(previous) }
        return nil
    }

    /// Takes a host off Rex's host list. Nothing on the host itself changes.
    public func removeHost(id: String) async -> Bool {
        guard let local = localControl() else { return false }
        let destination = Self.remoteHosts(await Self.rawHosts(local)).first(where: { $0.id == id })?.destination
        guard (try? await local.request("hosts.remove", ["id": id])) != nil else { return false }
        if let destination { HostTunnels.shared.reset(destination) }
        return true
    }

    /// Adds a host to Rex's own host list (what "Add Remote Host…" does in Rex.app). Returns false on any failure.
    public func addHost(destination: String) async -> Bool {
        guard let c = localControl() else { return false }
        var endpoint = destination.trimmingCharacters(in: .whitespaces)
        if !endpoint.contains("://") { endpoint = "ssh://" + endpoint }
        let name = endpoint.split(separator: "@").last.map(String.init)
            ?? endpoint.replacingOccurrences(of: "ssh://", with: "")
        let label = String(name.split(separator: ":").first ?? Substring(name)).prefix(64)
        guard !label.isEmpty else { return false }
        return (try? await c.request("hosts.put", ["host": ["label": String(label), "endpoints": [endpoint]]])) != nil
    }

    public func createSession(label: String, host: RemoteHost? = nil) async -> String? {
        let params: JSON = ["label": label,
                            "initial_windows": [["layout": ["block": ["flavor": "com.superlogical.terminal.shell"]]]]]
        guard let host else {
            guard let c = localControl(), let reply = try? await c.request("session.create", params) else { return nil }
            return reply["session_id"] as? String
        }
        return await withCheckedContinuation { cont in
            DispatchQueue.global().async {
                do {
                    let path = try HostTunnels.shared.socketPath(for: host.destination)
                    let client = ControlClient(socketPath: path, clientName: "Rex Float")
                    _ = try client.connect()
                    defer { client.close() }
                    let box = ResultBox()
                    client.call("session.create", params) { box.fulfil($0) }
                    cont.resume(returning: try box.wait(timeout: 10)["session_id"] as? String)
                } catch { cont.resume(returning: nil) }
            }
        }
    }
}

final class ResultBox: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var result: Result<JSON, Error>?
    func fulfil(_ value: Result<JSON, Error>) {
        lock.lock(); if result == nil { result = value }; lock.unlock()
        semaphore.signal()
    }
    func wait(timeout: TimeInterval) throws -> JSON {
        guard semaphore.wait(timeout: .now() + timeout) == .success else { throw ControlError.timeout("request") }
        lock.lock(); defer { lock.unlock() }
        return try result!.get()
    }
}
