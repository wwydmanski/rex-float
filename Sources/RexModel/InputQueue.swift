import Foundation
import RexProtocol

/// Sends terminal input in order, one request at a time, merging whatever queued up while the
/// previous request was in flight (the same scheme RexPocket uses). Keystrokes keep their order.
/// Do not pipeline: the server runs writes sent back to back out of order (Tests/Latency --order).
final class InputQueue: @unchecked Sendable {
    typealias Sender = (_ text: String, _ done: @escaping @Sendable () -> Void) -> Void

    private let lock = NSLock()
    private var buffer = Data()
    private var inFlight = false
    private var generation = 0
    private var sender: Sender?
    private let batchLimit = 32 * 1024

    func attach(_ sender: @escaping Sender) {
        lock.lock()
        generation += 1
        buffer = Data()
        inFlight = false
        self.sender = sender
        lock.unlock()
    }

    func detach() {
        lock.lock()
        generation += 1
        buffer = Data()
        inFlight = false
        sender = nil
        lock.unlock()
    }

    func enqueue(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        guard sender != nil else { lock.unlock(); return }
        buffer.append(data)
        let start = !inFlight
        if start { inFlight = true }
        lock.unlock()
        if start { sendNext() }
    }

    private func sendNext() {
        lock.lock()
        guard let sender, !buffer.isEmpty else {
            inFlight = false
            lock.unlock()
            return
        }
        var count = min(buffer.count, batchLimit)
        // Never cut a UTF-8 sequence in the middle.
        if count < buffer.count {
            while count > 0 && buffer[buffer.startIndex + count] & 0xC0 == 0x80 { count -= 1 }
            if count == 0 { count = min(buffer.count, batchLimit) }
        }
        let chunk = buffer.prefix(count)
        buffer = Data(buffer.dropFirst(count))
        let token = generation
        lock.unlock()
        sender(String(decoding: chunk, as: UTF8.self)) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let current = self.generation == token
            self.lock.unlock()
            if current { self.sendNext() }
        }
    }
}
