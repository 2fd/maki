import DBCore
import DBLanguage

/// What a server says about itself in the handshake:
/// https://www.mongodb.com/docs/manual/reference/command/hello/#output
struct ServerDescription: Sendable, Hashable {
    enum Role: Sendable, Hashable {
        case standalone, primary, secondary
        /// `mongos`, the entry of a sharded cluster.
        case router
        /// A member that cannot serve queries: arbiter, hidden, starting up…
        case other
    }

    /// The first version with `OP_MSG` (MongoDB 3.6). Compatible servers such as DocumentDB still report old versions.
    private static let oldestWireVersion = 6

    let role: Role
    let replicaSet: String?
    /// Members that hold data, as the replica set knows them.
    let members: [HostPort]
    let primary: HostPort?
    let tags: [String: String]
    /// Identifies this connection in `$currentOp`.
    let connectionID: Int64?
    /// Identifies the server process, to know if two connections reached the same one.
    let processID: MongoValue?
    let maximumDocumentSize: Int
    let hasSessions: Bool
    let mechanisms: [String]?

    init(hello: MongoDocument) throws(DBError) {
        let isWritable = hello["isWritablePrimary"] == .bool(true) || hello["ismaster"] == .bool(true)
        replicaSet = hello["setName"]?.stringValue
        role = if hello["msg"]?.stringValue == "isdbgrid" {
            .router
        } else if replicaSet != nil {
            isWritable ? .primary : hello["secondary"] == .bool(true) && hello["hidden"] != .bool(true) ? .secondary : .other
        } else {
            hello["isreplicaset"] == .bool(true) ? .other : .standalone
        }

        let version = hello["maxWireVersion"]?.integerValue ?? 0
        guard version >= Self.oldestWireVersion else {
            throw .unsupported("This server is too old. MongoDB 3.6 is the oldest version that this app can talk to.")
        }
        let names = ["hosts", "passives"].flatMap { hello[$0]?.arrayValue ?? [] }
        members = names.prefix(100).compactMap { $0.stringValue.flatMap(HostPort.init(mongoAddress:)) }
        primary = hello["primary"]?.stringValue.flatMap(HostPort.init(mongoAddress:))
        tags = Dictionary((hello["tags"]?.documentValue ?? [:]).map { ($0.key, $0.value.stringValue ?? "") }) { first, _ in first }
        connectionID = hello["connectionId"]?.integerValue
        processID = hello["topologyVersion"]?.documentValue?["processId"] ?? hello["me"]
        let size = hello["maxBsonObjectSize"]?.integerValue ?? 0
        maximumDocumentSize = size > 0 ? Int(clamping: min(size, Int64(WireMessage.maximumSize))) : 16 << 20
        hasSessions = hello["logicalSessionTimeoutMinutes"]?.integerValue != nil
        mechanisms = hello["saslSupportedMechs"]?.arrayValue?.compactMap(\.stringValue)
    }

    var supportsTransactions: Bool { hasSessions && (role == .primary || role == .router) }
}

extension HostPort {
    /// `host:port` or `[ipv6]:port`, as replica sets write their members.
    init?(mongoAddress text: String) {
        guard let colon = text.lastIndex(of: ":"), let port = Int(text[text.index(after: colon)...]), (1...65535).contains(port) else { return nil }
        var host = text[..<colon]
        if host.hasPrefix("["), host.hasSuffix("]") { host = host.dropFirst().dropLast() }
        guard !host.isEmpty else { return nil }
        self.init(host: String(host), port: port)
    }
}
