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

/// One `/api/data` connection (`rex.data.bytes.v1`) that sends a file to the server: HELLO with the
/// ticket from `upload_begin`, WELCOME, the file's bytes in messages of at most 64 KiB, then an empty
/// message, which ends our input. A reader keeps answering pings meanwhile, and the server ends the
/// stream with a close code: 1000 is `ok`, anything else (or no code) is a failure.
public final class ByteUpload: @unchecked Sendable {
    public enum Failure: Error { case rejected(UInt8), badWelcome }
    public static let chunkBytes = 64 * 1024

    private let ws: WebSocketConnection
    private let finished = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var code: UInt16?

    public init(socketPath: String, ticket: Data) throws {
        precondition(ticket.count == 16)
        ws = try WebSocketConnection(socketPath: socketPath, path: "/api/data", subprotocol: "rex.data.bytes.v1")
        try ws.send(binary: Data([0x01]) + ticket)
        guard case .binary(let welcome) = try ws.receive() else { throw Failure.badWelcome }
        guard welcome.count >= 32, welcome[welcome.startIndex] == 0x81 else {
            throw Failure.rejected(welcome.count >= 2 ? welcome[welcome.startIndex + 1] : 0)
        }
        let thread = Thread { [ws, finished, weak self] in
            while (try? ws.receive()) != nil {}
            if let self { self.lock.lock(); self.code = ws.closeCode; self.lock.unlock() }
            finished.signal()
        }
        thread.name = "rexfloat.upload"
        thread.start()
    }

    /// Sends `size` bytes of the file and ends the input; `sent` gets each chunk's length.
    public func send(_ file: FileHandle, size: Int, sent: (Int) -> Void = { _ in }) throws {
        var left = size
        while left > 0 {
            guard let chunk = try file.read(upToCount: min(left, Self.chunkBytes)), !chunk.isEmpty else {
                throw CocoaError(.fileReadCorruptFile)  // the file shrank since it was measured
            }
            try ws.send(binary: chunk)
            left -= chunk.count
            sent(chunk.count)
        }
        try ws.send(binary: Data())
    }

    /// Waits for the server to end the stream; true for `ok`.
    public func waitForOK(timeout: TimeInterval) -> Bool {
        guard finished.wait(timeout: .now() + timeout) == .success else { ws.close(); return false }
        lock.lock(); defer { lock.unlock() }
        return code == 1000
    }

    public func cancel() { ws.close() }
}
