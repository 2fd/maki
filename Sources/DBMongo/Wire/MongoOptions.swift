import DBCore
import DBLanguage
import DBNet

/// What the connection string options mean for this driver. Names ignore case, as the connection string specification asks.
struct MongoOptions: Sendable, Hashable {
    struct ReadPreference: Sendable, Hashable {
        enum Mode: String, CaseIterable, Sendable { case primary, primaryPreferred, secondary, secondaryPreferred, nearest }
        var mode = Mode.primary
        var tags: [String: String] = [:]

        /// Value of `$readPreference`. The mode `primary` is never sent.
        var document: MongoDocument {
            var document: MongoDocument = ["mode": .string(mode.rawValue)]
            if !tags.isEmpty {
                let fields = tags.sorted { $0.key < $1.key }.map { MongoDocument.Field(key: $0.key, value: .string($0.value)) }
                document["tags"] = [.document(MongoDocument(fields))]
            }
            return document
        }
    }

    /// Database that has the user.
    let authenticationSource: String
    /// `nil` lets the server say which ones the user has.
    let mechanism: SCRAMClient.Mechanism?
    let replicaSet: String?
    let isDirect: Bool
    let readPreference: ReadPreference
    let concerns: Concerns
    let applicationName: String

    init(_ config: ConnectionConfig) throws(DBError) {
        func option(_ name: String) -> String? {
            config.options.first { $0.key.lowercased() == name && !$0.value.isEmpty }?.value
        }
        authenticationSource = option("authsource") ?? config.database.flatMap { $0.isEmpty ? nil : $0 } ?? "admin"
        replicaSet = option("replicaset")
        isDirect = option("directconnection")?.lowercased() == "true"
        applicationName = option("appname") ?? AppIdentity.appName
        concerns = try Concerns(option)

        guard option("loadbalanced")?.lowercased() != "true" else {
            throw .unsupported("Connections with loadBalanced=true are not supported.")
        }
        if let name = option("authmechanism"), name.uppercased() != "DEFAULT" {
            guard let mechanism = SCRAMClient.Mechanism(rawValue: name.uppercased()) else {
                throw .unsupported("The authentication mechanism “\(name)” is not supported. Use SCRAM-SHA-256 or SCRAM-SHA-1.")
            }
            self.mechanism = mechanism
        } else {
            mechanism = nil
        }

        var preference = ReadPreference()
        if let name = option("readpreference") {
            guard let mode = ReadPreference.Mode.allCases.first(where: { $0.rawValue.lowercased() == name.lowercased() }) else {
                throw .unsupported("“\(name)” is not a valid readPreference.")
            }
            preference.mode = mode
        }
        for pair in (option("readpreferencetags") ?? "").split(separator: ",") {
            let parts = pair.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { throw .unsupported("readPreferenceTags has the form name:value,name:value.") }
            preference.tags[String(parts[0])] = String(parts[1])
        }
        readPreference = preference
    }
}
