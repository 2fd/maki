import DBCore
import DBLanguage
import DBNet

/// What the connection string options mean for this driver. Names ignore case, as the connection string specification asks.
struct MongoOptions: Sendable, Hashable {
    enum Mechanism: Sendable, Hashable {
        case scram(SCRAMClient.Mechanism)
        /// `MONGODB-X509`
        case certificate
    }

    /// Database that has the user.
    let authenticationSource: String
    /// `nil` lets the server say which ones the user has.
    let mechanism: Mechanism?
    let replicaSet: String?
    let isDirect: Bool
    /// The only host sends each connection to one of the routers of a sharded cluster (ATL-2):
    /// https://github.com/mongodb/specifications/blob/master/source/load-balancers/load-balancers.md
    let isLoadBalanced: Bool
    let readPreference: ReadPreference
    let concerns: Concerns
    let applicationName: String

    init(_ config: ConnectionConfig) throws(DBError) {
        func option(_ name: String) -> String? {
            config.options.first { $0.key.lowercased() == name && !$0.value.isEmpty }?.value
        }
        func isOn(_ name: String) -> Bool { option(name)?.lowercased() == "true" }
        authenticationSource = config.authenticationDatabase
        replicaSet = option("replicaset")
        isDirect = isOn("directconnection")
        applicationName = option("appname") ?? AppIdentity.appName
        concerns = try Concerns(option)
        mechanism = try option("authmechanism").flatMap { name throws(DBError) in try Self.mechanism(name) }
        readPreference = try ReadPreference(mode: option("readpreference"), tagSets: config.readPreferenceTagSets)

        isLoadBalanced = isOn("loadbalanced")
        guard isLoadBalanced else { return }
        let conflict: String? = if replicaSet != nil {
            "replicaSet"
        } else if isDirect {
            "directConnection=true"
        } else if let limit = option("srvmaxhosts"), limit != "0" {
            "srvMaxHosts"
        } else {
            nil
        }
        if let conflict { throw .unsupported("loadBalanced=true and \(conflict) cannot go together. Remove the one that is not of this server.") }
        guard config.hosts.count == 1 else { throw .unsupported("loadBalanced=true needs exactly one host, and there are \(config.hosts.count).") }
    }

    /// - Returns: `nil` for the default.
    private static func mechanism(_ name: String) throws(DBError) -> Mechanism? {
        let another = "Create a database user with a password or a certificate, and connect with it."
        switch name.uppercased() {
        case "DEFAULT": return nil
        case "MONGODB-X509": return .certificate
        case SCRAMClient.Mechanism.sha256.rawValue: return .scram(.sha256)
        case SCRAMClient.Mechanism.sha1.rawValue: return .scram(.sha1)
        // Explained, because Atlas offers them next to the ones that work (ATL-5).
        case "MONGODB-OIDC": throw .unsupported("Single sign-on (MONGODB-OIDC) is not supported. \(another)")
        case "MONGODB-AWS": throw .unsupported("The login with AWS IAM (MONGODB-AWS) is not supported in MongoDB. \(another)")
        case "GSSAPI": throw .unsupported("Kerberos (GSSAPI) is not supported. \(another)")
        case "PLAIN":
            throw .unsupported("The login with authMechanism=PLAIN is not supported, because it sends the password as it is. "
                + "In FerretDB 2, remove it: its users log in with SCRAM-SHA-256. For LDAP: \(another)")
        default: throw .unsupported("The authentication mechanism “\(name)” is not supported. Use SCRAM-SHA-256, SCRAM-SHA-1 or MONGODB-X509.")
        }
    }
}

/// Which members of a replica set serve the reads:
/// https://github.com/mongodb/specifications/blob/master/source/server-selection/server-selection.md
struct ReadPreference: Sendable, Hashable {
    enum Mode: String, CaseIterable, Sendable { case primary, primaryPreferred, secondary, secondaryPreferred, nearest }

    var mode = Mode.primary
    /// Tried in order: a set only counts when no server has all the tags of the ones before it. The empty one takes any server. Without
    /// sets, any server is good.
    private(set) var tagSets: [[String: String]] = []

    /// - Parameter tagSets: Each one as `name:value,name:value`.
    init(mode name: String?, tagSets texts: [String]) throws(DBError) {
        if let name {
            guard let mode = Mode.allCases.first(where: { $0.rawValue.lowercased() == name.lowercased() }) else {
                throw .unsupported("“\(name)” is not a valid readPreference.")
            }
            self.mode = mode
        }
        for text in texts { tagSets.append(try Self.tags(text)) }
        // It says nothing by itself.
        if tagSets.allSatisfy(\.isEmpty) { tagSets = [] }
        guard tagSets.isEmpty || mode != .primary else {
            throw .unsupported("readPreferenceTags chooses among the secondary servers, and this connection reads from the primary. "
                + "Add readPreference=secondary or readPreference=secondaryPreferred, or remove the tags.")
        }
    }

    private static func tags(_ text: String) throws(DBError) -> [String: String] {
        var tags: [String: String] = [:]
        for pair in text.split(separator: ",") {
            let parts = pair.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty else { throw .unsupported("readPreferenceTags has the form name:value,name:value.") }
            tags[String(parts[0])] = String(parts[1])
        }
        return tags
    }

    /// The position of the first set whose tags the server has. Lower is better, and `nil` is not good at all.
    func rank(of tags: [String: String]) -> Int? {
        guard !tagSets.isEmpty else { return 0 }
        return tagSets.firstIndex { $0.allSatisfy { tags[$0.key] == $0.value } }
    }

    /// Value of `$readPreference`. The mode `primary` is never sent.
    var document: MongoDocument {
        var document: MongoDocument = ["mode": .string(mode.rawValue)]
        if !tagSets.isEmpty {
            document["tags"] = .array(tagSets.map { tags in
                .document(MongoDocument(tags.sorted { $0.key < $1.key }.map { .init(key: $0.key, value: .string($0.value)) }))
            })
        }
        return document
    }
}
