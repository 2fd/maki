import DBCore
import Foundation
import Security
import Synchronization

/// Speaks HTTP/1.1 on loopback, as written by each test: what goes wrong is what matters.
final class HTTPTestServer: Sendable {
    struct Request: Sendable {
        let line: String
        /// Names in lowercase.
        let headers: [String: String]
        let body: Data
    }

    private let server: TestServer
    private let received: Received
    let scheme: String
    var requests: [Request] { received.requests.withLock { $0 } }
    var clientCertificates: [Data] { server.clientCertificates }
    var connectionCount: Int { server.connectionCount }

    private final class Received: Sendable { let requests = Mutex<[Request]>([]) }

    /// `answer` runs for each request, and writes what it wants. The connection stays open after it.
    init(identity: SecIdentity? = nil, needsClientCertificate: Bool = false,
         answer: @escaping @Sendable (Request, Peer) async throws -> Void) async throws {
        let received = Received()
        scheme = identity == nil ? "http" : "https"
        server = try await TestServer(identity: identity, needsClientCertificate: needsClientCertificate) { peer, _ in
            var buffer = Data()
            while true {
                guard let request = try await Self.read(from: peer, &buffer) else { return }
                received.requests.withLock { $0.append(request) }
                try await answer(request, peer)
            }
        }
        self.received = received
    }

    func url(_ path: String = "/", host: String = "127.0.0.1") -> URL { URL(string: "\(scheme)://\(host):\(server.port)\(path)")! }

    private static func read(from peer: Peer, _ buffer: inout Data) async throws -> Request? {
        while true {
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let lines = String(decoding: buffer[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                let pairs = lines.dropFirst().map { $0.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) } }
                let headers = Dictionary(pairs.map { ($0[0].lowercased(), $0.count > 1 ? $0[1] : "") }) { $1 }
                let length = Int(headers["content-length"] ?? "") ?? 0
                if buffer.endIndex - end.upperBound >= length {
                    let body = Data(buffer[end.upperBound..<(end.upperBound + length)])
                    buffer = Data(buffer[(end.upperBound + length)...])
                    return Request(line: lines[0], headers: headers, body: body)
                }
            }
            let data = try await peer.receive()
            guard !data.isEmpty else { return nil }
            buffer.append(data)
        }
    }
}

extension Peer {
    func answer(_ body: Data, status: String = "200 OK", headers: [String: String] = [:]) async throws {
        let fields = headers.merging(["Content-Length": "\(body.count)"]) { $1 }.map { "\($0): \($1)\r\n" }.joined()
        try await send(Data("HTTP/1.1 \(status)\r\n\(fields)\r\n".utf8) + body)
    }
    func answer(_ body: String, status: String = "200 OK", headers: [String: String] = [:]) async throws {
        try await answer(Data(body.utf8), status: status, headers: headers)
    }

    /// The start of an answer whose length nobody knows yet.
    func startChunks() async throws { try await send("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n") }
    func chunk(_ data: Data) async throws { try await send(Data("\(String(data.count, radix: 16))\r\n".utf8) + data + Data("\r\n".utf8)) }
    func chunk(_ text: String) async throws { try await chunk(Data(text.utf8)) }
    func endChunks() async throws { try await send("0\r\n\r\n") }
}
