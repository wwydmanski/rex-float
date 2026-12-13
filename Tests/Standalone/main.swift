import Foundation
import RexProtocol

// XCTest is not available with the Command Line Tools, so these run as a plain executable:
// scripts/test-unit.sh. They cover protocol framing and decoding only: no terminal content.
var failures = 0
func check(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
    if !condition() { failures += 1; print("FAIL line \(line): \(message)") }
}

// --- WebSocket framing
do {
    let mask: [UInt8] = [1, 2, 3, 4]
    let payload = Data("hello".utf8)
    let encoded = WebSocketFrame.encode(opcode: .text, payload: payload, mask: mask)
    var parser = WebSocketFrame.Parser()
    var frame: WebSocketFrame.Frame?
    for byte in encoded { parser.feed(Data([byte])); if let f = try parser.next() { frame = f } }
    check(frame == .init(fin: true, opcode: 1, payload: payload), "masked text frame round trip")

    let big = Data(repeating: 0xAB, count: 70_000)
    var p2 = WebSocketFrame.Parser()
    p2.feed(WebSocketFrame.encode(opcode: .binary, payload: big, mask: mask))
    let f1 = try p2.next()
    check(f1?.payload == big, "64-bit length frame")
    let medium = Data(repeating: 7, count: 300)
    p2.feed(WebSocketFrame.encode(opcode: .binary, payload: medium, mask: mask))
    let f2 = try p2.next()
    check(f2?.payload == medium, "16-bit length frame")

    var p3 = WebSocketFrame.Parser()
    p3.feed(Data([0x41, 0x00]))
    do { _ = try p3.next(); check(false, "reserved bits rejected") } catch { check(true, "") }
    check(WebSocketFrame.acceptKey(for: "dGhlIHNhbXBsZSBub25jZQ==") == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", "RFC 6455 accept key")
}

// --- Stream decoder: snapshot boundary, rex messages, split delivery
func record(tag: UInt16, payload: [UInt8]) -> [UInt8] {
    var out: [UInt8] = [UInt8(tag & 0xFF), UInt8(tag >> 8)]
    let n = UInt32(payload.count)
    out += [UInt8(n & 0xFF), UInt8((n >> 8) & 0xFF), UInt8((n >> 16) & 0xFF), UInt8(n >> 24)]
    out += [0, 0, 0, 0]
    return out + payload
}
do {
    let snapshot: [UInt8] = Array("GHOSTSNP".utf8) + [1, 0] + record(tag: 1, payload: [1, 2, 3]) + record(tag: 6, payload: [])
    let message = Array("\u{1B}_rex1;42;{\"type\":\"resize\",\"cols\":90,\"rows\":20}\u{1B}\\".utf8)
    let foreign = Array("\u{1B}_rex1;43;{}\u{1B}\\".utf8)
    let stream = snapshot + Array("ab".utf8) + message + Array("cd".utf8) + foreign + Array("ef".utf8)

    for chunkSize in [1, 2, 3, 7, stream.count] {
        let decoder = StreamDecoder(nonce: 42)
        var snap = Data(), out = Data(), messages: [String] = [], order = ""
        var index = 0
        while index < stream.count {
            let end = min(index + chunkSize, stream.count)
            for feed in decoder.feed(Data(stream[index..<end])) {
                switch feed {
                case .snapshot(let d): snap.append(d); order += "s"
                case .snapshotEnd: order += "e"
                case .output(let d): out.append(d); order += "o"
                case .message(let d): messages.append(String(decoding: d, as: UTF8.self)); order += "m"
                }
            }
            index = end
        }
        check(Array(snap) == snapshot, "snapshot bytes intact (chunk \(chunkSize))")
        check(String(decoding: out, as: UTF8.self) == "abcd" + String(decoding: foreign, as: UTF8.self) + "ef",
              "output keeps foreign APC, drops ours (chunk \(chunkSize))")
        check(messages == ["{\"type\":\"resize\",\"cols\":90,\"rows\":20}"], "one rex message (chunk \(chunkSize))")
        check(order.first == "s" && order.contains("e") && order.contains("m"), "snapshot first, message in the stream (chunk \(chunkSize))")
    }
    // Message position relative to output is preserved: "ab" before, "cd" after.
    let ordered = StreamDecoder(nonce: 42)
    let feeds = ordered.feed(Data(stream))
    var text = ""
    for f in feeds {
        switch f {
        case .output(let d): text += String(decoding: d, as: UTF8.self)
        case .message: text += "|"
        case .snapshot, .snapshotEnd: break
        }
    }
    check(text.hasPrefix("ab|cd"), "message sits between ab and cd")

    let plain = StreamDecoder(nonce: 1)
    check(plain.feed(Data("hello world".utf8)) == [.output(Data("hello world".utf8))], "stream without snapshot is output")
    let withEnd = StreamDecoder(nonce: 1).feed(Data(snapshot))
    check(withEnd.last == .snapshotEnd, "snapshotEnd follows the last snapshot byte")
    let bad = StreamDecoder(nonce: 1)
    let broken = Array("GHOSTSNP".utf8) + [1, 0, 1, 0, 0xFF, 0xFF, 0xFF, 0x7F, 0, 0, 0, 0] + Array("x".utf8)
    _ = bad.feed(Data(broken))
    check(bad.feed(Data("y".utf8)) == [.output(Data("y".utf8))], "bad framing falls back to output")
}

check(TerminalDataStream.decodeTicket("AAAAAAAAAAAAAAAAAAAAAA") == Data(count: 16), "ticket decodes (base64url, no padding)")
check(TerminalDataStream.decodeTicket("AAAA") == nil, "short ticket rejected")

if failures == 0 { print("Unit checks passed") } else { print("\(failures) failure(s)"); exit(1) }
