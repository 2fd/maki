import DBCore
import DBLanguage
import Foundation
@testable import DBMongo

/// What dumps and restores need from a server, as https://www.mongodb.com/docs/manual/reference/command/ describes it.
extension FakeDatabase {
    /// Reads of one instant, outside of transactions: https://www.mongodb.com/docs/manual/reference/read-concern-snapshot/
    struct Snapshots: Sendable {
        /// Only replica sets have them.
        var areSupported = false
        /// Compatible servers may take the option and ignore it.
        var areIgnored = false
        var areGone = false
        /// Before MongoDB 8.0, there are none of capped collections.
        var unsupportedCollections: Set<String> = []
        /// What the database had at the first read.
        private(set) var frozen: [String: [MongoDocument]] = [:]
        private(set) var instant: MongoValue?

        /// `nil` when the command does not ask for a snapshot.
        mutating func instant(of command: MongoDocument, _ collections: [String: [MongoDocument]]) throws -> MongoValue? {
            guard let concern = command["readConcern"]?.documentValue, concern["level"] == "snapshot", !areIgnored else { return nil }
            guard command["lsid"] != nil else { throw Failure(code: 72, name: "InvalidOptions", message: "a snapshot needs a session") }
            guard areSupported, !unsupportedCollections.contains(command.first?.value.stringValue ?? "") else {
                throw Failure(code: 72, name: "InvalidOptions", message: "read concern level snapshot is not supported here")
            }
            guard let wanted = concern["atClusterTime"] else {
                frozen = collections
                instant = .timestamp(seconds: 1_700_000_000, increment: 3)
                return instant
            }
            guard wanted == instant else { throw Failure(code: 72, name: "InvalidOptions", message: "atClusterTime of nothing") }
            try admitMore(command["lsid"])
            return instant
        }

        func admitMore(_ session: MongoValue?) throws {
            if areGone, session != nil { throw Failure(code: 239, name: "SnapshotTooOld", message: "Read timestamp is older than the oldest available timestamp.") }
        }
    }

    /// What an archive has no place for.
    struct Surroundings: Sendable {
        /// Of this database, although servers keep them in `admin`: https://www.mongodb.com/docs/manual/core/security-users/
        var users: [MongoDocument] = []
        var roles: [MongoDocument] = []
        /// Only routers know it.
        var sharded: Set<String> = []
        var mayAskForShards = true
        /// Collections and views with one. `nil` when nothing in the server makes them.
        var searched: Set<String>?
        /// Not in the role `readWrite`: https://www.mongodb.com/docs/manual/reference/built-in-roles/
        var canBypassValidation = true

        func searchIndexes(of name: String) throws -> [MongoDocument] {
            guard let searched else { throw Failure(code: 31082, name: "SearchNotEnabled", message: "Using Atlas Search Database Commands requires additional configuration") }
            return searched.contains(name) ? [["name": "default"]] : []
        }
    }

    func surround(_ change: @Sendable (inout Surroundings) -> Void) { change(&surroundings) }

    /// Questions about the database. `nil` when it is none of them.
    func tell(_ command: MongoDocument, _ name: String) throws -> MongoDocument? {
        switch command.first?.key {
        case "usersInfo", "rolesInfo":
            guard hasDatabasePrivileges else { throw Failure(code: 13, name: "Unauthorized", message: "not authorized on shop to execute command") }
            let isUsers = command.first?.key == "usersInfo", list = isUsers ? surroundings.users : surroundings.roles
            return [isUsers ? "users" : "roles": .array(list.map(MongoValue.document)), "ok": .double(1)]
        case "collStats":
            guard surroundings.mayAskForShards else { throw Failure(code: 13, name: "Unauthorized", message: "unauthorized") }
            guard !views.contains(name) else { throw Failure(code: 166, name: "CommandNotSupportedOnView", message: "is a view") }
            return role == .mongos ? ["ns": .string("shop.\(name)"), "sharded": .bool(surroundings.sharded.contains(name)), "ok": .double(1)] : ["ok": .double(1)]
        default: return nil
        }
    }

    func set(version: String) { self.version = version }
    func set(options: MongoDocument, of collection: String) { self.options[collection] = options }
    func set(identifier: Data, of collection: String) { identifiers[collection] = identifier }
    func set(_ documents: [MongoDocument], of collection: String) { collections[collection] = documents }
    func change(_ change: @Sendable (inout Snapshots) -> Void) { change(&snapshots) }
    func add(view name: String, on source: String, _ pipeline: MongoValue = []) {
        addView(name, [])
        options[name] = ["viewOn": .string(source), "pipeline": pipeline]
    }

    /// Commands that change what the database has. `nil` when it is none of them.
    func manage(_ command: MongoDocument, _ name: String) throws -> MongoDocument? {
        switch command.first?.key {
        case "create": try create(MongoDocument(command.filter { !["create", "$db", "lsid"].contains($0.key) }), name)
        case "drop":
            guard collections[name] != nil else { throw Failure(code: 26, name: "NamespaceNotFound", message: "ns not found") }
            guard !name.hasPrefix("system.") else { throw Failure(code: 20, name: "IllegalOperation", message: "can't drop system collection") }
            for name in [name, "system.buckets.\(name)"] {
                (collections[name], indexes[name], options[name]) = (nil, nil, nil)
                views.remove(name)
                timeSeries.remove(name)
                surroundings.sharded.remove(name)
            }
        case "createIndexes": try createIndexes(command["indexes"]?.arrayValue?.compactMap(\.documentValue) ?? [], name)
        case "collMod":
            guard timeSeries.contains(name), command["timeseriesBucketsMayHaveMixedSchemaData"] == true else {
                throw Failure(code: 72, name: "InvalidOptions", message: "unknown change")
            }
            options[name]?["mixed"] = true
        default: return nil
        }
        return ["ok": .double(1)]
    }

    private func create(_ options: MongoDocument, _ name: String) throws {
        let known: Set<String> = ["capped", "size", "max", "validator", "validationLevel", "validationAction", "collation", "viewOn", "pipeline", "timeseries",
                                  "expireAfterSeconds", "clusteredIndex", "changeStreamPreAndPostImages", "storageEngine", "indexOptionDefaults", "encryptedFields"]
        if let unknown = options.first(where: { !known.contains($0.key) }) {
            throw Failure(code: 40415, name: "Location40415", message: "BSON field 'create.\(unknown.key)' is an unknown field.")
        }
        guard collections[name] == nil else {
            guard self.options[name] == options else { throw Failure(code: 48, name: "NamespaceExists", message: "namespace shop.\(name) already exists") }
            return
        }
        collections[name] = []
        self.options[name] = options
        if options["viewOn"] != nil { views.insert(name) }
        if options["timeseries"] != nil {
            timeSeries.insert(name)
            if !version.hasPrefix("8.3") { collections["system.buckets.\(name)"] = [] }
        }
    }

    private func createIndexes(_ new: [MongoDocument], _ name: String) throws {
        guard !new.isEmpty else { throw Failure(code: 2, name: "BadValue", message: "Must specify at least one index to create") }
        var list = indexes[name] ?? []
        for index in new {
            guard let key = index["key"]?.documentValue, let title = index["name"]?.stringValue else {
                throw Failure(code: 9, name: "FailedToParse", message: "an index needs a key and a name")
            }
            if index["unique"] == true, let field = key.first?.key {
                let values = (collections[name] ?? []).map { $0[field] ?? .null }
                guard Set(values).count == values.count else { throw Failure(code: 11000, name: "DuplicateKey", message: "E11000 duplicate key in \(title)") }
            }
            guard !list.contains(where: { $0["name"] == index["name"] }) else { continue }
            var index = index
            index["v"] = 2
            list.append(index)
        }
        indexes[name] = list
    }

    /// Only understands validators of the form `{field: {$exists: true}}`. Buckets with `mixed` need permission of the collection.
    func refusal(of document: MongoDocument, in name: String, bypasses: Bool) -> Failure? {
        if !bypasses, options[name]?["encryptedFields"] != nil, document["__safeContent__"] != nil {
            return Failure(code: 2, name: "BadValue", message: "Cannot insert a document with field name __safeContent__")
        }
        if !bypasses, let field = options[name]?["validator"]?.documentValue?.first?.key, document[field] == nil {
            return Failure(code: 121, name: "DocumentValidationFailure", message: "Document failed validation")
        }
        if document["mixed"] == true, options[name.replacing("system.buckets.", with: "")]?["mixed"] == nil {
            return Failure(code: 408, name: "CannotInsertTimeseriesBucketsWithMixedSchema", message: "Cannot insert mixed bucket")
        }
        return nil
    }
}
