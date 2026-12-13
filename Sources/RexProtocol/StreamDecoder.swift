import Foundation

public enum TerminalFeed: Equatable, Sendable {
    case snapshot(Data)
    /// The snapshot is complete (its FINISH record was seen); everything after is live output.
    case snapshotEnd
    case output(Data)
    /// Rex's own message (`resize`, theme…) at its exact position in the byte stream: the JSON text.
    case message(Data)
}

/// Splits a `/api/data` byte stream into the GHOSTSNP snapshot and program output, and drops
/// Rex's own `ESC _ rex1;<nonce>;… ESC \` messages. Port of RexPocket's StreamDecoder (rev 2d75446).
/// Not thread-safe: one reader feeds it in order.
public final class StreamDecoder {
    private static let magic = Array("GHOSTSNP".utf8)
    private static let headerBytes = 10
    private static let tagFinish = 6
    private static let maxRecord = 64 * 1024 * 1024
    private static let maxHeld = 64 * 1024
    private static let prefixBytes = magic.count + 2

    private let nonceText: [UInt8]
    private var pendingOutput = Data()
    private var decided = false
    private var held = Data()
    private var snapshotDone = false
    private var seen = 0
    private var snapshotEnd = -1
    private var header = [UInt8](repeating: 0, count: headerBytes)
    private var headerHave = 0
    private var payloadLeft = 0
    private var finishing = false

    public init(nonce: UInt64) { nonceText = Array(String(nonce).utf8) }

    public func feed(_ bytes: Data) -> [TerminalFeed] {
        guard !bytes.isEmpty else { return [] }
        if snapshotDone { return output(bytes) }
        var out: [TerminalFeed] = []
        let rest = snapshot(bytes, &out)
        if !rest.isEmpty { out += output(rest) }
        return out
    }

    private func snapshot(_ chunk: Data, _ out: inout [TerminalFeed]) -> Data {
        var data = chunk
        if !decided {
            held.append(data)
            if held.count < Self.magic.count { return Data() }
            decided = true
            data = held
            held = Data()
            if Array(data.prefix(Self.magic.count)) != Self.magic {
                snapshotDone = true
                return data
            }
        }
        let bytes = [UInt8](data)
        let start = seen
        var i = 0
        if seen < Self.prefixBytes {
            let n = min(Self.prefixBytes - seen, bytes.count)
            seen += n
            i = n
        }
        while i < bytes.count && snapshotEnd < 0 {
            if payloadLeft > 0 {
                let n = min(payloadLeft, bytes.count - i)
                payloadLeft -= n; seen += n; i += n
                if payloadLeft == 0 && finishing { snapshotEnd = seen }
                continue
            }
            header[headerHave] = bytes[i]; headerHave += 1; i += 1; seen += 1
            if headerHave < Self.headerBytes { continue }
            let tag = Int(header[0]) | Int(header[1]) << 8
            let payload = Int(header[2]) | Int(header[3]) << 8 | Int(header[4]) << 16 | Int(header[5]) << 24
            headerHave = 0
            if payload < 0 || payload > Self.maxRecord { snapshotEnd = seen; break }
            if tag == Self.tagFinish { finishing = true }
            payloadLeft = payload
            if payloadLeft == 0 && finishing { snapshotEnd = seen }
        }
        let split = snapshotEnd >= 0 ? snapshotEnd - start : bytes.count
        if split > 0 { out.append(.snapshot(Data(bytes[0..<split]))) }
        if snapshotEnd < 0 { return Data() }
        snapshotDone = true
        out.append(.snapshotEnd)
        return split < bytes.count ? Data(bytes[split...]) : Data()
    }

    private func output(_ bytes: Data) -> [TerminalFeed] {
        pendingOutput.append(bytes)
        let (feeds, rest) = strip([UInt8](pendingOutput))
        pendingOutput = Data(rest)
        return feeds
    }

    private enum Match { case mine(bodyStart: Int, bodyEnd: Int, next: Int), partial, notMine }

    private func strip(_ b: [UInt8]) -> ([TerminalFeed], [UInt8]) {
        var feeds: [TerminalFeed] = []
        // Fast path: no ESC means nothing of Rex's can be in this chunk.
        if !b.contains(0x1B) { return ([.output(Data(b))], []) }
        var out = [UInt8]()
        out.reserveCapacity(b.count)
        func flush() {
            if !out.isEmpty { feeds.append(.output(Data(out))); out.removeAll(keepingCapacity: true) }
        }
        var i = 0
        let end = b.count
        while i < end {
            if b[i] == 0x1B && i + 1 >= end { flush(); return (feeds, Array(b[i...])) }
            if b[i] == 0x1B && b[i + 1] == 0x5F {
                switch match(b, i, end) {
                case .mine(let bodyStart, let bodyEnd, let next):
                    flush()
                    feeds.append(.message(Data(b[bodyStart..<bodyEnd])))
                    i = next
                case .partial:
                    if end - i <= Self.maxHeld { flush(); return (feeds, Array(b[i...])) }
                    out.append(b[i]); i += 1
                case .notMine:
                    out.append(b[i]); i += 1
                }
                continue
            }
            out.append(b[i]); i += 1
        }
        flush()
        return (feeds, [])
    }

    private func match(_ b: [UInt8], _ start: Int, _ end: Int) -> Match {
        var i = start + 2
        for c in Array("rex1;".utf8) {
            if i >= end { return .partial }
            if b[i] != c { return .notMine }
            i += 1
        }
        for c in nonceText {
            if i >= end { return .partial }
            if b[i] != c { return .notMine }
            i += 1
        }
        if i >= end { return .partial }
        if b[i] != 0x3B { return .notMine }
        i += 1
        let bodyStart = i
        while i < end {
            if b[i] == 0x1B && i + 1 < end && b[i + 1] == 0x5C { return .mine(bodyStart: bodyStart, bodyEnd: i, next: i + 2) }
            i += 1
        }
        return .partial
    }
}
