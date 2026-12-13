import Foundation

public enum Request: String, CaseIterable, Sendable {
    case sessions, windows, blocks, keymap, events

    func arguments(socket: URL) -> [String] {
        let flags = ["--server", "unix://" + socket.path(percentEncoded: true),
                     "--autostart=false", "--timeout", "3s"]
        let args: [String] = switch self {
        case .sessions: ["ls", "--quiet", "--short=false"]
        case .windows: ["window", "ls", "--all", "--quiet", "--short=false"]
        case .blocks: ["block", "ls", "--all", "--quiet", "--short=false"]
        case .keymap: ["api", "call", "client.keymap"]
        case .events: ["events", "--all", "--json"]
        }
        return flags + args
    }
}

public enum ProbeError: Error {
    case commandFailed, invalidResponse, noEvent
}

public struct Control {
    public init() {}

    private func start(_ request: Request) throws -> (Process, FileHandle) {
        let socket = URL.homeDirectory.appending(path: "Library/Application Support/rex/server.sock")
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["rex"] + request.arguments(socket: socket)
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        return (process, pipe.fileHandleForReading)
    }

    // Only counts leave the probe. The CLI owns WebSocket framing and negotiation.
    public func count(_ request: Request) throws -> Int {
        let (process, output) = try start(request)
        defer {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        if request == .events {
            // A second read-only client should generate a join/leave event.
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.8) {
                if process.isRunning { _ = try? Control().count(.sessions) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                if process.isRunning { process.terminate() }
            }
            var buffer = Data()
            while let chunk = try output.read(upToCount: 4096), !chunk.isEmpty {
                buffer.append(chunk)
                if let end = buffer.firstIndex(of: 10) {
                    return try Self.validate(buffer.prefix(upTo: end), for: request)
                }
                guard buffer.count < 8 * 1024 * 1024 else { throw ProbeError.invalidResponse }
            }
            throw ProbeError.noEvent
        }
        let data = try output.readToEnd() ?? Data()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw ProbeError.commandFailed }
        return try Self.validate(data, for: request)
    }

    static func validate(_ data: Data, for request: Request) throws -> Int {
        switch request {
        case .keymap:
            _ = try JSONDecoder().decode(ClientKeymapResponse.self, from: data)
            return 1
        case .events:
            struct Event: Decodable { let type: String }
            guard !(try JSONDecoder().decode(Event.self, from: data)).type.isEmpty else {
                throw ProbeError.invalidResponse
            }
            return 1
        default:
            guard let text = String(data: data, encoding: .utf8) else { throw ProbeError.invalidResponse }
            let ids = text.split(whereSeparator: \.isNewline)
            guard ids.allSatisfy({ !$0.contains(where: \.isWhitespace) }),
                  Set(ids).count == ids.count else { throw ProbeError.invalidResponse }
            return ids.count
        }
    }
}
