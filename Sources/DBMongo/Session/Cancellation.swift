import DBCore
import DBLanguage

/// Stops what a connection is doing, from another connection of the same user, who can always stop its own work (ENG-3):
/// https://www.mongodb.com/docs/manual/reference/command/killOp/
///
/// `killSessions` would also reach the shards of a cluster, but it needs a session in every command and Atlas refuses it.
extension MongoDialer {
    private static let maximumOperations = 16

    /// - Returns: False when the server gives no way to do it. Closing the connection is what is left then.
    func stopWork(of connection: MongoConnection, in product: MongoProduct) async throws -> Bool {
        guard product == .dataFederation || connection.server.connectionID != nil else { return false }
        let helper = try await open(for: .help)
        defer { helper.socket.close() }
        let operations = product == .dataFederation ? try await Self.federatedOperations(of: connection, helper.socket)
            : try await Self.operations(of: connection, helper, in: product)
        let identifiers = operations.compactMap { $0["opid"] }.prefix(Self.maximumOperations)
        for identifier in identifiers { _ = try await helper.socket.run(["killOp": 1, "op": identifier]) }
        return !identifiers.isEmpty
    }

    private static func operations(of connection: MongoConnection, _ helper: MongoConnection, in product: MongoProduct) async throws -> [MongoDocument] {
        guard let id = connection.server.connectionID, helper.server.isSameProcess(as: connection.server) else { return [] }
        do {
            // The operations of this router only, which nobody needs a privilege to see:
            // https://www.mongodb.com/docs/manual/reference/operator/aggregation/currentOp/
            let scope: MongoDocument = helper.server.role == .router ? ["localOps": true] : [:]
            return try documents(in: await helper.socket.run([
                "aggregate": 1, "pipeline": [["$currentOp": .document(scope)], ["$match": ["connectionId": .int64(id)]]], "cursor": [:],
            ]))
        } catch let failure as ServerFailure {
            guard product == .atlas else { throw failure }
            // Free and Flex clusters refuse the stage, but not the old command for the operations of the same user. Their connections go through
            // a proxy, so the number alone could be the one of an application that uses the same user.
            let reply = try await helper.socket.run(["currentOp": 1, "$ownOps": true, "connectionId": .int64(id)])
            return (reply["inprog"]?.arrayValue ?? []).compactMap(\.documentValue).filter { operation in
                operation["connectionId"]?.integerValue == id && operation["appName"]?.stringValue == connection.applicationName
            }
        }
    }

    /// Data Federation does not say the number of a connection, but it says the name of its application:
    /// https://www.mongodb.com/docs/atlas/data-federation/admin/determine-query-status/
    private static func federatedOperations(of connection: MongoConnection, _ socket: MongoSocket) async throws -> [MongoDocument] {
        // Another one means that the name is not of this connection only.
        guard connection.hasOwnName else { return [] }
        return try documents(in: await socket.run(["aggregate": 1, "pipeline": [["$currentOp": [:]]], "cursor": [:]])).filter { operation in
            operation["clientMetadata"]?.documentValue?["application"]?.documentValue?["name"]?.stringValue == connection.applicationName
        }
    }

    /// The first batch is enough for one connection.
    private static func documents(in reply: MongoDocument) -> [MongoDocument] {
        (reply["cursor"]?.documentValue?["firstBatch"]?.arrayValue ?? []).compactMap(\.documentValue)
    }
}
