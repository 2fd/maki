import CryptoKit
import DBCore
import Foundation
import Synchronization

/// Asks a service what a statement reads and costs, without running it (BQ-2). It happens before the user is asked, so what it says to the
/// requester is only what the user would not have to approve.
struct EstimateDesk: Sendable {
    struct Answer: Sendable {
        /// `nil` when the session cannot tell.
        var estimate: QueryEstimate?
        var guarantee: ReadOnlyGuarantee
    }

    /// Nobody approves these, and each one is a request to the service.
    private static let maximumAtOnce = 4
    private static let connectionLimit = Duration.seconds(60)
    static let answerLimit = Duration.seconds(30)
    static let wholeLimit = connectionLimit + answerLimit

    let sessions: any SessionProviding
    private let places = Places(count: maximumAtOnce)

    init(sessions: any SessionProviding) { self.sessions = sessions }

    /// In the other services an estimate would need a session that the user did not approve, and they have nothing to say.
    static func isUseful(for connection: ConnectionConfig) -> Bool {
        switch connection.serviceKind {
        case .bigquery: true
        case .postgres, .mysql, .sqlite, .d1, .turso, .redis, .memcached, .mongodb: false
        }
    }

    /// Opens a session only for this. The one that runs the statement is another (RO-8).
    func ask(about statement: String, on connection: ConnectionConfig) async throws(Refusal) -> Answer {
        guard let place = places.take() else { throw .denied(.queueFull) }
        defer { withExtendedLifetime(place) {} }
        let session: any DatabaseSession
        do {
            session = try await withDeadline(Self.connectionLimit) { [sessions] in
                try await sessions.openSession(for: connection, purpose: .agent(readOnly: connection.agentAccess != .readWrite))
            }
        } catch { throw .connecting(error, hiding: ConnectionMask(connection)) }
        do {
            let answer = Answer(estimate: try await Self.estimate(statement, with: session), guarantee: await session.readOnlyGuarantee)
            await session.close()
            return answer
        } catch {
            await session.close()
            throw .estimating(error, on: connection)
        }
    }

    static func estimate(_ statement: String, with session: any DatabaseSession) async throws -> QueryEstimate? {
        guard let session = session as? any QueryEstimating else { return nil }
        return try await withDeadline(answerLimit) { try await session.estimate(statement) }
    }
}

/// What the last session of each connection said about who stops changes (D14). It tells the user something before there is a session, and
/// the broker checks it again before it runs what was approved.
final class KnownGuarantees: Sendable {
    /// By the hash of the connection, because the user may delete it, and its password must not stay here.
    private let known = Mutex<[ConnectionConfig.ID: (connection: Data, guarantee: ReadOnlyGuarantee)]>([:])

    /// - Parameter connection: only what matters to agents, so that a change of color does not count.
    func remember(_ guarantee: ReadOnlyGuarantee, of connection: ConnectionConfig) {
        let hash = Self.hash(of: connection)
        known.withLock { $0[connection.id] = (hash, guarantee) }
    }

    /// Of exactly this connection. After any change in it, nobody knows.
    func guarantee(of connection: ConnectionConfig) -> ReadOnlyGuarantee {
        let hash = Self.hash(of: connection)
        return known.withLock { $0[connection.id] }.flatMap { $0.connection == hash ? $0.guarantee : nil } ?? .unchecked
    }

    private static func hash(of connection: ConnectionConfig) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        // Encoding plain Codable structs cannot fail.
        return Data(SHA256.hash(data: try! encoder.encode(connection)))
    }
}
