import Foundation
import RexProtocol
import RexModel

// Keystroke latency to a remote Rex host: a disposable session, one key at a time, time from
// terminal.write to the write's reply and to the next output (the echo). Prints timings only.
// Usage: latency-probe ssh://user@host [--order]   (or unix:/path/to/forwarded.sock)
// Build: source scripts/swift-env.sh; $SWIFTC ${SWIFT_FLAGS[@]} -I .build Tests/Latency/main.swift .build/libRexModel.a .build/libRexProtocol.a -o .build/latency-probe
setvbuf(stdout, nil, _IONBF, 0)
let destination = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "ssh://ubuntu@witek-dev"
let path = destination.hasPrefix("unix:") ? String(destination.dropFirst(5)) : try HostTunnels.shared.socketPath(for: destination)
let client = ControlClient(socketPath: path, clientName: "rexfloat-latency")
_ = try client.connect()
let created = try await client.request("session.create", ["label": "rexfloat-latency-\(Int.random(in: 1000...9999))",
    "initial_windows": [["layout": ["block": ["flavor": "com.superlogical.terminal.shell"]]]]])
let sid = created["session_id"] as! String
_ = try await client.request("session.attach", ["session_id": sid])
let blocks = try await client.request("session.list_blocks", ["session_id": sid])
let bid = (blocks["blocks"] as! [JSON]).compactMap { $0["block_id"] as? String }.first!

final class Clock: @unchecked Sendable {
    let lock = NSLock(); var feeds: [Double] = []
    func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }
    func add() { lock.lock(); feeds.append(now()); lock.unlock() }
    func firstFeed(after t: Double) -> Double? { lock.lock(); defer { lock.unlock() }; return feeds.first { $0 > t } }
}
let clock = Clock()
let ticketReply = try await client.request("data.connect", ["session_id": sid, "block_id": bid, "data_ref_id": "terminal",
                                                             "subprotocol": "rex.data.terminal.v1"])
let stream = TerminalDataStream(socketPath: path, ticket: TerminalDataStream.decodeTicket(ticketReply["ticket"] as! String)!)
Thread { try? stream.run(onReady: {}, onFeed: { _ in clock.add() }) }.start()
try await Task.sleep(nanoseconds: 3_000_000_000)

func write(_ s: String, _ done: @escaping @Sendable () -> Void) {
    client.call("com.superlogical.terminal.write", ["session_id": sid, "block_id": bid, "args": ["data": s]]) { _ in done() }
}

var replies: [Double] = [], echoes: [Double] = []
for _ in 0..<12 {
    let t0 = clock.now()
    let box = Clock()
    write("x") { box.add() }
    try await Task.sleep(nanoseconds: 700_000_000)
    if let r = box.feeds.first { replies.append(r - t0) }
    if let e = clock.firstFeed(after: t0) { echoes.append(e - t0) }
}
func stats(_ a: [Double]) -> String {
    let s = a.sorted(); guard !s.isEmpty else { return "n/a" }
    return String(format: "min %.0f  median %.0f  max %.0f ms", s.first!, s[s.count / 2], s.last!)
}
print("write reply:", stats(replies))
print("echo:       ", stats(echoes))
write("\u{15}") {}   // clear the line

// Ordering: 300 writes sent without waiting for replies must reach the program in order.
if CommandLine.arguments.contains("--order") {
    let file = "/tmp/rexfloat-order-\(Int.random(in: 1000...9999)).txt"
    write("stty -echo; cat > \(file)\n") {}
    try await Task.sleep(nanoseconds: 1_500_000_000)
    var expected = ""
    for i in 0..<300 { let piece = "\(i)," ; expected += piece; write(piece) {} }
    write("\n\u{04}") {}
    try await Task.sleep(nanoseconds: 3_000_000_000)
    let host = destination.replacingOccurrences(of: "ssh://", with: "")
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
    p.arguments = ["-o", "BatchMode=yes", host, "cat \(file); rm -f \(file)"]
    let out = Pipe(); p.standardOutput = out; try p.run(); p.waitUntilExit()
    let got = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    let gotParts = (got ?? "").split(separator: ",").map(String.init)
    let inOrder = gotParts == gotParts.sorted { (Int($0) ?? -1) < (Int($1) ?? -1) }
    print(got == expected ? "order: kept (300 pipelined writes)"
          : "order: differs, got \(gotParts.count) of 300 pieces, \(inOrder ? "in order" : "OUT OF ORDER")")
}
try await Task.sleep(nanoseconds: 500_000_000)
stream.close()
_ = try? await client.request("session.destroy", ["session_id": sid])
client.close()
HostTunnels.shared.closeAll()
