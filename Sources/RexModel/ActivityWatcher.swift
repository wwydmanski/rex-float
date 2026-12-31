import Foundation
import RexProtocol

/// Watches what programs report (OSC 7501) in every session of one Rex server, and says when one
/// finishes, needs the user or fails: for the activity sounds. Only states pass through here, never
/// terminal content or the programs' messages (N2).
public final class ActivityWatcher: @unchecked Sendable {
    /// A program's state changed to `state` in `sessionID`/`blockID` (any state; the same one again is not a change).
    public typealias Handler = @Sendable (_ state: Activity, _ sessionID: String, _ blockID: String) -> Void

    private let socketPath: @Sendable () -> String?
    private let onChange: Handler
    private let lock = NSLock()
    private var client: ControlClient?
    private var states: [String: Activity] = [:]
    private var stopped = false
    private var generation = 0

    /// `socketPath` is asked again at every (re)connection; nil means not now.
    public init(socketPath: @escaping @Sendable () -> String?, onChange: @escaping Handler) {
        self.socketPath = socketPath
        self.onChange = onChange
    }

    public func start() {
        lock.lock(); stopped = false; generation += 1; let g = generation; lock.unlock()
        DispatchQueue.global().async { [weak self] in self?.connect(g) }
    }

    public func stop() {
        lock.lock(); stopped = true; generation += 1; let c = client; client = nil; lock.unlock()
        c?.close()
    }

    private func connect(_ g: Int) {
        lock.lock(); let live = !stopped && g == generation; lock.unlock()
        guard live else { return }
        guard let path = socketPath() else { retry(g); return }
        let c = ControlClient(socketPath: path, clientName: "Rex Float")
        c.onEvent = { [weak self] event in self?.handle(event) }
        c.onClose = { [weak self] _ in self?.retry(g) }
        guard (try? c.connect()) != nil else { retry(g); return }
        lock.lock()
        guard !stopped, g == generation else { lock.unlock(); c.close(); return }
        client = c
        lock.unlock()
        // Every session's events, block events included, without joining any session.
        c.call("session.attach_all", ["event_scope": "all"]) { _ in }
    }

    private func retry(_ g: Int) {
        lock.lock(); let live = !stopped && g == generation; client = live ? nil : client; lock.unlock()
        guard live else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [weak self] in self?.connect(g) }
    }

    func handle(_ event: JSON) {
        guard event["type"] as? String == "session_event", let payload = event["payload"] as? JSON,
              let sid = payload["session_id"] as? String, let inner = payload["event"] as? JSON else { return }
        let body = inner["payload"] as? JSON ?? [:]
        switch inner["type"] as? String {
        case "block_event":
            guard let block = body["block_id"] as? String, let name = body["name"] as? String else { return }
            let fields = body["payload"] as? JSON ?? [:]
            switch name {
            case "program_status_changed":
                let key = sid + "|" + block + "|" + (fields["id"] as? String ?? "")
                let state = (fields["record"] as? JSON).map { Activity(state: $0["state"] as? String ?? "idle") } ?? .idle
                lock.lock(); let before = states[key]; states[key] = state; lock.unlock()
                if state != before { onChange(state, sid, block) }
            case "program_status_removed":
                lock.lock()
                for id in fields["ids"] as? [String] ?? [] { states[sid + "|" + block + "|" + id] = nil }
                lock.unlock()
                onChange(.idle, sid, block)
            default: break
            }
        case "block_closed":
            guard let block = body["block_id"] as? String else { return }
            let prefix = sid + "|" + block + "|"
            lock.lock(); states = states.filter { !$0.key.hasPrefix(prefix) }; lock.unlock()
        default: break
        }
    }
}
