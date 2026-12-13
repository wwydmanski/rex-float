import Foundation
import RexProtocol

/// What a pane stream needs from the session it belongs to. Answers nil while the control
/// connection is down or the session is not attached yet.
protocol PaneHost: AnyObject, Sendable {
    func paneConnection() -> (control: ControlClient, sessionID: String, socketPath: String)?
    func paneIsActive() -> Bool
}

/// The mirrored terminal of one block: its data stream (reopened after any drop, with a new
/// snapshot), its ordered input queue and its size/ownership. Runs on its own thread so that
/// several panes stream side by side. Terminal bytes are only handed to the sink, never kept.
final class PaneStream: @unchecked Sendable {
    let blockID: String
    private weak var host: PaneHost?
    private let onOpened: @Sendable () -> Void
    private let onFeed: @Sendable (TerminalFeed) -> Void
    private let onFinished: @Sendable () -> Void
    let input = InputQueue()

    private let lock = NSLock()
    private var closed = false
    private var stream: TerminalDataStream?
    private var open = false
    private var owning = false
    private var desiredSize: (Int, Int, Int, Int)?
    private var lastSentSize: (Int, Int, Int, Int)?
    private let wake = DispatchSemaphore(value: 0)

    init(blockID: String, host: PaneHost,
         onOpened: @escaping @Sendable () -> Void,
         onFeed: @escaping @Sendable (TerminalFeed) -> Void,
         onFinished: @escaping @Sendable () -> Void) {
        self.blockID = blockID
        self.host = host
        self.onOpened = onOpened
        self.onFeed = onFeed
        self.onFinished = onFinished
        input.attach { [weak self] text, done in
            guard let self, let conn = self.host?.paneConnection() else { done(); return }
            conn.control.call("com.superlogical.terminal.write",
                              ["session_id": conn.sessionID, "block_id": self.blockID, "args": ["data": text]]) { _ in done() }
        }
        let thread = Thread { [weak self] in self?.run() }
        thread.name = "rexfloat.pane"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private var isClosed: Bool { lock.lock(); defer { lock.unlock() }; return closed }

    private func run() {
        var failures = 0
        while !isClosed {
            guard let conn = host?.paneConnection() else {
                _ = wake.wait(timeout: .now() + 0.25)
                continue
            }
            do {
                let box = ResultBox()
                conn.control.call("data.connect", [
                    "session_id": conn.sessionID, "block_id": blockID, "data_ref_id": "terminal",
                    "subprotocol": "rex.data.terminal.v1",
                ]) { box.fulfil($0) }
                let reply = try box.wait(timeout: 10)
                guard let text = reply["ticket"] as? String,
                      let ticket = TerminalDataStream.decodeTicket(text) else { throw ControlError.invalidResponse }
                let stream = TerminalDataStream(socketPath: conn.socketPath, ticket: ticket)
                lock.lock()
                if closed { lock.unlock(); break }
                self.stream = stream
                lock.unlock()
                try? stream.run(onReady: { [weak self] in
                    guard let self else { return }
                    failures = 0
                    self.onOpened()
                    self.lock.lock(); self.open = true; self.owning = false; self.lastSentSize = nil; self.lock.unlock()
                    if self.host?.paneIsActive() == true { self.claim() }
                }, onFeed: onFeed)
            } catch {
                failures += 1
            }
            lock.lock(); stream = nil; open = false; owning = false; lock.unlock()
            if isClosed { break }
            _ = wake.wait(timeout: .now() + min(0.2 * Double(failures + 1), 2))
        }
        input.detach()
        onFinished()
    }

    /// Stops for good; `onFinished` follows on the stream thread once no more feeds can arrive.
    func close() {
        lock.lock()
        closed = true
        let s = stream
        lock.unlock()
        releaseOwnership()
        s?.close()
        wake.signal()
    }

    /// Drops the current stream only (the control connection went away); the loop reopens it.
    func interrupt() {
        lock.lock(); let s = stream; lock.unlock()
        s?.close()
        wake.signal()
    }

    // MARK: Size and ownership

    func setActive(_ active: Bool) {
        if active { claim() } else { releaseOwnership() }
    }

    func resize(cols: Int, rows: Int, cellWidth: Int, cellHeight: Int) {
        lock.lock(); desiredSize = (max(cols, 1), max(rows, 1), max(cellWidth, 1), max(cellHeight, 1)); lock.unlock()
        if host?.paneIsActive() == true { sendSizeIfNeeded() }
    }

    private func claim() {
        guard let conn = host?.paneConnection() else { return }
        lock.lock(); lastSentSize = nil; let isOpen = open; lock.unlock()
        guard isOpen else { return }
        conn.control.call("session.own_block", ["session_id": conn.sessionID, "block_ids": [blockID], "mode": "take"]) { [weak self] _ in
            guard let self else { return }
            self.lock.lock(); self.owning = true; self.lock.unlock()
            self.sendSizeIfNeeded()
        }
    }

    private func releaseOwnership() {
        lock.lock(); let was = owning; owning = false; lastSentSize = nil; lock.unlock()
        guard was, let conn = host?.paneConnection() else { return }
        conn.control.call("session.disown_block", ["session_id": conn.sessionID, "block_ids": [blockID]])
    }

    private func sendSizeIfNeeded() {
        guard let conn = host?.paneConnection() else { return }
        lock.lock()
        guard let size = desiredSize, open else { lock.unlock(); return }
        if let last = lastSentSize, last == size { lock.unlock(); return }
        lastSentSize = size
        lock.unlock()
        conn.control.call("com.superlogical.terminal.resize", [
            "session_id": conn.sessionID, "block_id": blockID,
            "args": ["columns": size.0, "rows": size.1, "cell_width_px": size.2, "cell_height_px": size.3],
        ])
    }
}
