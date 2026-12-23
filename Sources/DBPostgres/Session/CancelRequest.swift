import DBCore
import DBNet
import Foundation

/// Asks the server, over a second connection, to stop what the first one is running (ENG-3).
struct CancelRequest: Sendable {
    /// The one of the connection that runs the statement: another server knows nothing about it.
    let route: ServerRoute
    /// Also with its client certificate, without which some servers take no connection.
    let tls: TLSConfig
    let key: BackendKey
    /// Whether the connection that runs the statement uses TLS.
    let isEncrypted: Bool

    private static let limit = Duration.seconds(5)

    /// Returns when the server took the request, or after a while. The server never says if it worked. Cancelling the calling
    /// task does not cut it short: a request on its way could hit the next statement.
    func send() async {
        await Task.detached { [self] in
            try? await withTimeout(Self.limit, "") { try await deliver() }
        }.value
    }

    private func deliver() async throws {
        var tls = tls
        // Whoever reads the key can cancel the queries of this connection, so `prefer` must not fall back to plaintext here.
        if !isEncrypted { tls.mode = .disable } else if tls.mode == .prefer { tls.mode = .require }
        let stream = try await route.openStream(tls: tls, timeout: Self.limit)
        defer { stream.close() }
        try await stream.write(FrontendMessage.cancelRequest(key))
        // The server hangs up after it signalled the other process.
        _ = try await stream.read(upTo: 1)
    }
}
