import Foundation

public typealias JSON = [String: Any]

public enum ControlError: Error {
    case notConnected
    case rejected(code: String, message: String)
    case timeout(String)
    case unsupportedRevision(server: Int)
    case invalidResponse
}

public struct ControlWelcome: Sendable {
    public let clientID: String
    public let apiRevision: Int
    public let maxMessageBytes: Int
}

/// The API revision this client was written against (`.build/rex-api.json`, Rex 1.0.1).
public let supportedAPIRevision = 31
/// The Rex release Rex Float was last tested with; another one gets a gentle warning, not a refusal.
public let testedRexVersion = "1.0.1"

public let defaultSocketPath: String =
    (FileManager.default.homeDirectoryForCurrentUser.path as NSString)
        .appendingPathComponent("Library/Application Support/rex/server.sock")

/// `rex.control.v1` over the local Unix socket: hello/welcome, request/response and events.
/// Terminal content never passes through logging here (N2).
public final class ControlClient: @unchecked Sendable {
    public typealias Reply = Result<JSON, Error>

    private let socketPath: String
    private let clientName: String
    private var connection: WebSocketConnection?
    private let lock = NSLock()
    private var pending: [String: (Reply) -> Void] = [:]
    private var nextID = 0
    public private(set) var welcome: ControlWelcome?

    public var onEvent: (@Sendable (JSON) -> Void)?
    public var onClose: (@Sendable (Error?) -> Void)?

    public init(socketPath: String = defaultSocketPath, clientName: String = "Rex Float") {
        self.socketPath = socketPath
        self.clientName = clientName
    }

    /// Connects, says hello and starts the reader thread. Blocking: call off the main thread.
    public func connect() throws -> ControlWelcome {
        let ws = try WebSocketConnection(socketPath: socketPath, path: "/api/control", subprotocol: "rex.control.v1")
        let hello: JSON = [
            "type": "hello", "api_revision": supportedAPIRevision, "api_min_revision": 0,
            "client": ["kind": "app", "platform": "other", "name": clientName, "version": "0.1.0"],
        ]
        try ws.send(text: Self.encode(hello))
        guard case .text(let text) = try ws.receive(), let object = Self.decode(text),
              object["type"] as? String == "welcome" else { throw ControlError.invalidResponse }
        let client = object["client"] as? JSON
        let limits = object["limits"] as? JSON
        let revision = object["api_revision"] as? Int ?? 0
        guard revision >= 1 else { throw ControlError.unsupportedRevision(server: revision) }
        let info = ControlWelcome(
            clientID: client?["id"] as? String ?? "", apiRevision: revision,
            maxMessageBytes: limits?["max_message_bytes"] as? Int ?? 65_536)
        lock.lock()
        connection = ws
        welcome = info
        lock.unlock()
        let thread = Thread { [weak self] in self?.readLoop(ws) }
        thread.name = "rexfloat.control.reader"
        thread.qualityOfService = .userInteractive
        thread.start()
        return info
    }

    private func readLoop(_ ws: WebSocketConnection) {
        var failure: Error?
        do {
            while true {
                guard case .text(let text) = try ws.receive(), let object = Self.decode(text) else { continue }
                switch object["type"] as? String {
                case "response":
                    guard let id = object["id"] as? String else { continue }
                    lock.lock()
                    let handler = pending.removeValue(forKey: id)
                    lock.unlock()
                    if let error = object["error"] as? JSON {
                        handler?(.failure(ControlError.rejected(
                            code: error["code"] as? String ?? "internal",
                            message: error["message"] as? String ?? "request failed")))
                    } else {
                        handler?(.success(object["payload"] as? JSON ?? [:]))
                    }
                case "event":
                    if let payload = object["payload"] as? JSON { onEvent?(payload) }
                default:
                    break
                }
            }
        } catch {
            failure = error
        }
        lock.lock()
        let waiting = pending
        pending = [:]
        let wasCurrent = connection === ws
        if wasCurrent { connection = nil }
        lock.unlock()
        for handler in waiting.values { handler(.failure(failure ?? ControlError.notConnected)) }
        if wasCurrent { onClose?(failure) }
    }

    public var isConnected: Bool {
        lock.lock(); defer { lock.unlock() }
        return connection != nil
    }

    /// Sends a request; `completion` runs on the reader thread.
    public func call(_ method: String, _ payload: JSON = [:], completion: ((Reply) -> Void)? = nil) {
        lock.lock()
        guard let ws = connection else {
            lock.unlock()
            completion?(.failure(ControlError.notConnected))
            return
        }
        nextID += 1
        let id = String(nextID)
        if let completion { pending[id] = completion }
        lock.unlock()
        let message: JSON = ["type": "request", "id": id, "method": method, "payload": payload]
        do {
            try ws.send(text: Self.encode(message))
        } catch {
            lock.lock()
            let handler = pending.removeValue(forKey: id)
            lock.unlock()
            handler?(.failure(error))
        }
    }

    public func request(_ method: String, _ payload: JSON = [:], timeout: TimeInterval = 5) async throws -> JSON {
        try await withCheckedThrowingContinuation { continuation in
            let gate = ResumeOnce(continuation)
            call(method, payload) { gate.resume($0) }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                gate.resume(.failure(ControlError.timeout(method)))
            }
        }
    }

    public func close() {
        lock.lock()
        let ws = connection
        lock.unlock()
        ws?.close()
    }

    static func encode(_ object: JSON) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    static func decode(_ text: String) -> JSON? {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? JSON
    }
}

private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<JSON, Error>?
    init(_ continuation: CheckedContinuation<JSON, Error>) { self.continuation = continuation }
    func resume(_ result: Result<JSON, Error>) {
        lock.lock()
        let taken = continuation
        continuation = nil
        lock.unlock()
        taken?.resume(with: result)
    }
}
