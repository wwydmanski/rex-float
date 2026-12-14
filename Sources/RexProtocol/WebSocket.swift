import CryptoKit
import Darwin
import Foundation

public enum WebSocketError: Error, Equatable {
    case connectFailed(Int32)
    case handshakeFailed
    case protocolViolation
    case closed
    case messageTooLarge
}

public enum WebSocketMessage: Equatable, Sendable {
    case text(String)
    case binary(Data)
}

/// RFC 6455 framing, kept free of I/O so it can be tested offline.
public enum WebSocketFrame {
    public static let maxMessageBytes = 256 * 1024 * 1024

    public enum Opcode: UInt8, Sendable {
        case continuation = 0x0, text = 0x1, binary = 0x2, close = 0x8, ping = 0x9, pong = 0xA
    }

    public struct Frame: Equatable, Sendable {
        public var fin: Bool
        public var opcode: UInt8
        public var payload: Data
        public init(fin: Bool, opcode: UInt8, payload: Data) { self.fin = fin; self.opcode = opcode; self.payload = payload }
    }

    /// Client frames are always masked.
    public static func encode(opcode: Opcode, payload: Data, mask: [UInt8]) -> Data {
        precondition(mask.count == 4)
        var out = Data()
        out.reserveCapacity(payload.count + 14)
        out.append(0x80 | opcode.rawValue)
        let length = payload.count
        if length < 126 {
            out.append(0x80 | UInt8(length))
        } else if length <= 0xFFFF {
            out.append(0x80 | 126)
            out.append(UInt8(length >> 8)); out.append(UInt8(length & 0xFF))
        } else {
            out.append(0x80 | 127)
            for shift in stride(from: 56, through: 0, by: -8) { out.append(UInt8((length >> shift) & 0xFF)) }
        }
        out.append(contentsOf: mask)
        var masked = [UInt8](payload)
        for index in masked.indices { masked[index] ^= mask[index & 3] }
        out.append(contentsOf: masked)
        return out
    }

    /// Incremental parser for server frames (unmasked, but masked frames are accepted).
    public struct Parser {
        private var buffer = Data()
        public init() {}

        public mutating func feed(_ data: Data) { buffer.append(data) }

        public mutating func next() throws -> Frame? {
            let bytes = buffer
            guard bytes.count >= 2 else { return nil }
            let base = bytes.startIndex
            let b0 = bytes[base], b1 = bytes[base + 1]
            if b0 & 0x70 != 0 { throw WebSocketError.protocolViolation }
            let masked = b1 & 0x80 != 0
            var length = Int(b1 & 0x7F)
            var offset = 2
            if length == 126 {
                guard bytes.count >= 4 else { return nil }
                length = Int(bytes[base + 2]) << 8 | Int(bytes[base + 3])
                offset = 4
            } else if length == 127 {
                guard bytes.count >= 10 else { return nil }
                var value: UInt64 = 0
                for i in 0..<8 { value = value << 8 | UInt64(bytes[base + 2 + i]) }
                guard value <= UInt64(maxMessageBytes) else { throw WebSocketError.messageTooLarge }
                length = Int(value)
                offset = 10
            }
            var mask: [UInt8] = []
            if masked {
                guard bytes.count >= offset + 4 else { return nil }
                mask = Array(bytes[(base + offset)..<(base + offset + 4)])
                offset += 4
            }
            guard bytes.count >= offset + length else { return nil }
            var payload = Data(bytes[(base + offset)..<(base + offset + length)])
            if masked {
                payload.withUnsafeMutableBytes { raw in
                    for i in 0..<raw.count { raw[i] ^= mask[i & 3] }
                }
            }
            buffer = Data(bytes[(base + offset + length)...])
            return Frame(fin: b0 & 0x80 != 0, opcode: b0 & 0x0F, payload: payload)
        }
    }

    public static func acceptKey(for key: String) -> String {
        let digest = Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
        return Data(digest).base64EncodedString()
    }
}

/// A blocking WebSocket client over an AF_UNIX stream socket. `receive()` is meant to be
/// called from one dedicated thread; `send` may be called from any thread.
public final class WebSocketConnection: @unchecked Sendable {
    private let fd: Int32
    private let writeLock = NSLock()
    private var parser = WebSocketFrame.Parser()
    private var fragments = Data()
    private var fragmentOpcode: UInt8 = 0
    private var isClosed = false
    private let stateLock = NSLock()
    public private(set) var subprotocol: String = ""
    /// The status code of the peer's close frame, once one arrived (nil if it sent none).
    public private(set) var closeCode: UInt16?

    public init(socketPath: String, path: String, subprotocol: String) throws {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw WebSocketError.connectFailed(errno) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard pathBytes.count < capacity else { Darwin.close(descriptor); throw WebSocketError.connectFailed(ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            for (i, b) in pathBytes.enumerated() { raw[i] = b }
            raw[pathBytes.count] = 0
        }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else { let code = errno; Darwin.close(descriptor); throw WebSocketError.connectFailed(code) }
        var noSigPipe: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        fd = descriptor
        // If the handshake throws, deinit closes the descriptor.
        try handshake(path: path, subprotocol: subprotocol)
    }

    deinit { shutdownSocket(); Darwin.close(fd) }

    private func handshake(path: String, subprotocol: String) throws {
        var keyBytes = [UInt8](repeating: 0, count: 16)
        for i in keyBytes.indices { keyBytes[i] = UInt8.random(in: 0...255) }
        let key = Data(keyBytes).base64EncodedString()
        let request = "GET \(path) HTTP/1.1\r\nHost: rex\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
            + "Sec-WebSocket-Key: \(key)\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: \(subprotocol)\r\n\r\n"
        try writeAll(Data(request.utf8))
        var head = Data()
        let terminator = Data("\r\n\r\n".utf8)
        while head.range(of: terminator) == nil {
            guard head.count < 16 * 1024 else { throw WebSocketError.handshakeFailed }
            let chunk = try readChunk(max: 1)  // byte-wise so no frame bytes are consumed
            head.append(chunk)
        }
        guard let text = String(data: head, encoding: .utf8) else { throw WebSocketError.handshakeFailed }
        let lines = text.components(separatedBy: "\r\n")
        guard let status = lines.first, status.contains(" 101 ") else { throw WebSocketError.handshakeFailed }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard headers["sec-websocket-accept"] == WebSocketFrame.acceptKey(for: key),
              headers["sec-websocket-protocol"] == subprotocol else { throw WebSocketError.handshakeFailed }
        self.subprotocol = subprotocol
    }

    private func readChunk(max: Int) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: max)
        while true {
            let count = read(fd, &buffer, max)
            if count > 0 { return Data(buffer[0..<count]) }
            if count == 0 { throw WebSocketError.closed }
            if errno == EINTR { continue }
            throw WebSocketError.closed
        }
    }

    private func writeAll(_ data: Data) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        try data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let count = write(fd, raw.baseAddress! + sent, raw.count - sent)
                if count > 0 { sent += count; continue }
                if count < 0 && errno == EINTR { continue }
                throw WebSocketError.closed
            }
        }
    }

    private func sendFrame(_ opcode: WebSocketFrame.Opcode, _ payload: Data) throws {
        var mask = [UInt8](repeating: 0, count: 4)
        for i in 0..<4 { mask[i] = UInt8.random(in: 0...255) }
        try writeAll(WebSocketFrame.encode(opcode: opcode, payload: payload, mask: mask))
    }

    public func send(text: String) throws { try sendFrame(.text, Data(text.utf8)) }
    public func send(binary: Data) throws { try sendFrame(.binary, binary) }

    /// Blocks until a complete message arrives. Throws `.closed` when the peer goes away.
    public func receive() throws -> WebSocketMessage {
        while true {
            while let frame = try parser.next() {
                switch frame.opcode {
                case WebSocketFrame.Opcode.ping.rawValue:
                    try? sendFrame(.pong, frame.payload)
                case WebSocketFrame.Opcode.pong.rawValue:
                    break
                case WebSocketFrame.Opcode.close.rawValue:
                    if frame.payload.count >= 2 {
                        closeCode = UInt16(frame.payload[frame.payload.startIndex]) << 8 | UInt16(frame.payload[frame.payload.startIndex + 1])
                    }
                    try? sendFrame(.close, frame.payload.prefix(2))
                    shutdownSocket()
                    throw WebSocketError.closed
                case WebSocketFrame.Opcode.continuation.rawValue:
                    guard fragmentOpcode != 0 else { throw WebSocketError.protocolViolation }
                    fragments.append(frame.payload)
                    guard fragments.count <= WebSocketFrame.maxMessageBytes else { throw WebSocketError.messageTooLarge }
                    if frame.fin { return try finish() }
                case WebSocketFrame.Opcode.text.rawValue, WebSocketFrame.Opcode.binary.rawValue:
                    guard fragmentOpcode == 0 else { throw WebSocketError.protocolViolation }
                    fragmentOpcode = frame.opcode
                    fragments = frame.payload
                    if frame.fin { return try finish() }
                default:
                    throw WebSocketError.protocolViolation
                }
            }
            parser.feed(try readChunk(max: 256 * 1024))
        }
    }

    private func finish() throws -> WebSocketMessage {
        defer { fragments = Data(); fragmentOpcode = 0 }
        if fragmentOpcode == WebSocketFrame.Opcode.text.rawValue {
            guard let text = String(data: fragments, encoding: .utf8) else { throw WebSocketError.protocolViolation }
            return .text(text)
        }
        return .binary(fragments)
    }

    public func close() {
        try? sendFrame(.close, Data([0x03, 0xE8]))
        shutdownSocket()
    }

    private func shutdownSocket() {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !isClosed else { return }
        isClosed = true
        shutdown(fd, SHUT_RDWR)
    }
}
