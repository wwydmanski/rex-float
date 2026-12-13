import Foundation

public enum DataStreamError: Error { case rejected, badWelcome }

/// One `/api/data` connection (`rex.data.terminal.v1`) for a single block: HELLO with a
/// one-time ticket, WELCOME with the stream nonce, then snapshot + output as `TerminalFeed`s.
public final class TerminalDataStream: @unchecked Sendable {
    private let socketPath: String
    private let ticket: Data
    private let lock = NSLock()
    private var connection: WebSocketConnection?
    private var stopped = false

    public init(socketPath: String = defaultSocketPath, ticket: Data) {
        precondition(ticket.count == 16)
        self.socketPath = socketPath
        self.ticket = ticket
    }

    /// Decodes the base64url ticket from `data.connect`.
    public static func decodeTicket(_ text: String) -> Data? {
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        guard let data = Data(base64Encoded: base64), data.count == 16 else { return nil }
        return data
    }

    /// Blocks until the stream ends. `onReady` runs once the WELCOME was received.
    public func run(onReady: () -> Void, onFeed: (TerminalFeed) -> Void) throws {
        let ws = try WebSocketConnection(socketPath: socketPath, path: "/api/data", subprotocol: "rex.data.terminal.v1")
        lock.lock()
        if stopped { lock.unlock(); ws.close(); return }
        connection = ws
        lock.unlock()
        try ws.send(binary: Data([0x01]) + ticket)
        guard case .binary(let welcome) = try ws.receive() else { throw DataStreamError.badWelcome }
        guard welcome.count >= 32, welcome[welcome.startIndex] == 0x81 else { throw DataStreamError.rejected }
        var nonce: UInt64 = 0
        for i in 0..<8 { nonce |= UInt64(welcome[welcome.startIndex + 24 + i]) << (8 * UInt64(i)) }
        let decoder = StreamDecoder(nonce: nonce)
        onReady()
        while true {
            guard case .binary(let chunk) = try ws.receive() else { continue }
            for feed in decoder.feed(chunk) { onFeed(feed) }
        }
    }

    public func close() {
        lock.lock()
        stopped = true
        let ws = connection
        lock.unlock()
        ws?.close()
    }
}
