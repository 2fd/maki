import Foundation
import Network
import Synchronization

/// Speaks HTTP/1.1 on loopback. What it answers is a matter of each fake.
final class LoopbackServer: Sendable {
    struct Request: Sendable {
        let method: String
        let path: String
        /// Names in lowercase.
        let headers: [String: String]
        let body: Data

        var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:] }
        var token: String? { headers["authorization"].flatMap { $0.hasPrefix("Bearer ") ? String($0.dropFirst(7)) : nil } }
    }

    private final class State: Sendable {
        let connections = Mutex<[NWConnection]>([])
        let requests = Mutex<[Request]>([])
    }
    private let state: State
    private let listener: NWListener
    let port: Int

    var requests: [Request] { state.requests.withLock { $0 } }
    func paths() -> [String] { requests.map { "\($0.method) \($0.path)" } }
    var url: URL { URL(string: "http://127.0.0.1:\(port)")! }

    init(answer: @escaping @Sendable (Request, Peer) async throws -> Void) async throws {
        let state = State(), queue = DispatchQueue(label: "LoopbackServer"), parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { connection in
            state.connections.withLock { $0.append(connection) }
            connection.start(queue: queue)
            Task {
                var buffer = Data()
                while let request = try? await Self.read(from: Peer(connection: connection), &buffer) {
                    state.requests.withLock { $0.append(request) }
                    do { try await answer(request, Peer(connection: connection)) } catch { return connection.forceCancel() }
                }
            }
        }
        port = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [weak listener] state in
                switch state {
                case .ready:
                    listener?.stateUpdateHandler = nil
                    continuation.resume(returning: Int(listener?.port?.rawValue ?? 0))
                case .failed(let error), .waiting(let error):
                    listener?.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
        (self.state, self.listener) = (state, listener)
    }

    deinit {
        listener.cancel()
        state.connections.withLock { $0.forEach { $0.forceCancel() } }
    }

    private static func read(from peer: Peer, _ buffer: inout Data) async throws -> Request? {
        while true {
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let lines = String(decoding: buffer[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                let pairs = lines.dropFirst().map { $0.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) } }
                let headers = Dictionary(pairs.map { ($0[0].lowercased(), $0.count > 1 ? $0[1] : "") }) { $1 }
                let length = Int(headers["content-length"] ?? "") ?? 0, first = lines[0].split(separator: " ")
                if buffer.endIndex - end.upperBound >= length, first.count == 3 {
                    let body = Data(buffer[end.upperBound..<(end.upperBound + length)])
                    buffer = Data(buffer[(end.upperBound + length)...])
                    return Request(method: String(first[0]), path: String(first[1]), headers: headers, body: body)
                }
            }
            let data = try await peer.receive()
            guard !data.isEmpty else { return nil }
            buffer.append(data)
        }
    }
}

struct Peer: Sendable {
    let connection: NWConnection

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    /// Empty at the end.
    func receive() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, _, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: data ?? Data()) }
            }
        }
    }

    func answer(_ body: Data, status: Int = 200, headers: [String: String] = [:]) async throws {
        let fields = ["Content-Type": "application/json", "Content-Length": "\(body.count)"].merging(headers) { $1 }.map { "\($0): \($1)\r\n" }.joined()
        try await send(Data("HTTP/1.1 \(status) Status\r\n\(fields)\r\n".utf8) + body)
    }
    func answer(_ body: String, status: Int = 200, headers: [String: String] = [:]) async throws { try await answer(Data(body.utf8), status: status, headers: headers) }

    func startChunks() async throws { try await send(Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)) }
    func chunk(_ text: String) async throws { try await send(Data("\(String(text.utf8.count, radix: 16))\r\n\(text)\r\n".utf8)) }
    func endChunks() async throws { try await send(Data("0\r\n\r\n".utf8)) }
    func reset() { connection.forceCancel() }
}

/// Waits for something that another task does.
func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<500 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return false
}
