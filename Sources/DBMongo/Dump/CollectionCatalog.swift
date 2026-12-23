import DBCore
import DBLanguage
import Foundation

/// What a server says about the collections of a database.
struct CollectionCatalog: Sendable {
    struct Entry: Sendable {
        let name: String
        /// As the server writes it.
        let type: String
        let kind: CollectionShape.Kind
        /// `nil` when this user cannot read them.
        let options: MongoDocument?
        let identifier: String?

        init?(_ document: MongoDocument, hasOptions: Bool) {
            guard let name = document["name"]?.stringValue else { return nil }
            self.name = name
            type = document["type"]?.stringValue ?? "collection"
            kind = CollectionShape.kind(of: document)
            options = hasOptions ? document["options"]?.documentValue ?? [:] : nil
            identifier = if case .binary(let bytes, _) = document["info"]?.documentValue?["uuid"] {
                bytes.map { byte in (byte < 16 ? "0" : "") + String(byte, radix: 16) }.joined()
            } else {
                nil
            }
        }
    }

    let operation: MongoLink.Operation
    let database: String

    /// In the order of their names, without the ones that belong to the server. A user with privileges on some collections only can know
    /// their names, and nothing about the others: https://www.mongodb.com/docs/manual/reference/command/listCollections/#required-access
    func entries() async throws -> (entries: [Entry], isComplete: Bool) {
        do {
            return (try await entries(of: ["listCollections": 1], hasOptions: true), true)
        } catch let failure as ServerFailure where failure.isAny(of: ServerFailure.Code.unauthorized) {
            return (try await names(), false)
        }
    }

    /// The same without options. Any user can ask for it.
    func names() async throws -> [Entry] {
        try await entries(of: ["listCollections": 1, "nameOnly": true, "authorizedCollections": true], hasOptions: false)
    }

    private func entries(of command: MongoDocument, hasOptions: Bool) async throws -> [Entry] {
        var entries: [Entry] = []
        try await CommandRunner(operation: operation, database: database).forEachDocument(command) { document in
            if let entry = Entry(document, hasOptions: hasOptions) { entries.append(entry) }
        }
        return entries.sorted { $0.name < $1.name }
    }

    /// `nil` when this user cannot read them.
    func indexes(of entry: Entry) async throws -> [MongoDocument]? {
        guard entry.kind != .view else { return [] }
        var indexes: [MongoDocument] = []
        do {
            try await CommandRunner(operation: operation, database: database).forEachDocument(["listIndexes": .string(entry.name)]) { indexes.append($0) }
            return indexes
        } catch let failure as ServerFailure where failure.isAny(of: ServerFailure.Code.unauthorized) {
            return nil
        } catch let failure as ServerFailure where failure.code == ServerFailure.Code.namespaceNotFound {
            // Dropped meanwhile.
            return []
        }
    }

    // MARK: What an archive has no place for

    /// Whether there are users or roles. They are in the database `admin`, whatever database they belong to, so its collections do not tell:
    /// https://www.mongodb.com/docs/manual/core/security-users/. `nil` when this user cannot know, and Atlas never says it.
    func hasUsers() async throws -> Bool? {
        do {
            for (command, field) in [("usersInfo", "users"), ("rolesInfo", "roles")] {
                guard let list = try await operation.call([command: 1], database: database, .first, .harmless)[field]?.arrayValue else { return nil }
                if !list.isEmpty { return true }
            }
            return false
        } catch is ServerFailure {
            return nil
        }
    }

    /// Whether a collection is distributed by a shard key. Only for routers. `nil` when this user cannot know.
    func isSharded(_ name: String) async throws -> Bool? {
        do {
            let reply = try await operation.call(["collStats": .string(name)], database: database, .first, .harmless)
            return if case .bool(let isSharded) = reply["sharded"] { isSharded } else { nil }
        } catch is ServerFailure {
            return nil
        }
    }

    enum SearchIndexes { case none, some, unknown, unsupported }

    /// https://www.mongodb.com/docs/manual/reference/operator/aggregation/listSearchIndexes/
    func searchIndexes(of name: String) async throws -> SearchIndexes {
        let command: MongoDocument = ["aggregate": .string(name), "pipeline": [["$listSearchIndexes": [:]]], "cursor": [:]]
        var count = 0
        do {
            try await CommandRunner(operation: operation, database: database).forEachDocument(command) { _ in count += 1 }
            return count > 0 ? .some : .none
        } catch let failure as ServerFailure {
            // The documentation of MongoDB 7 has this message and no code.
            let isUnsupported = failure.isAny(of: ServerFailure.Code.noSearch) || failure.error.message.contains("only supported with Atlas")
            return isUnsupported ? .unsupported : .unknown
        }
    }
}

/// The version of a MongoDB server. Its numbers decide what some commands accept.
struct ServerVersion: Sendable, Hashable {
    let numbers: [Int]
    let isGenuine: Bool

    /// - Parameter isGenuine: False for compatible servers, which report the version of the MongoDB that they imitate.
    init(buildInfo: MongoDocument, isGenuine: Bool) {
        let text = buildInfo["version"]?.stringValue ?? ""
        let numbers = text.prefix { $0.isASCII && ($0.isNumber || $0 == ".") }.split(separator: ".").prefix(3).map { Int($0) ?? 0 }
        self.numbers = numbers + Array(repeating: 0, count: 3 - numbers.count)
        self.isGenuine = isGenuine
    }

    /// Three numbers, which is what `mongorestore` understands.
    var text: String { numbers.map(String.init).joined(separator: ".") }

    func isAtLeast(_ major: Int, _ minor: Int) -> Bool { (numbers[0], numbers[1]) >= (major, minor) }

    /// Outside of transactions: https://www.mongodb.com/docs/manual/reference/read-concern-snapshot/
    var hasSnapshotReads: Bool { isAtLeast(5, 0) }

    /// From 6.0.7 on, if something makes them. Other servers say that they do not know what it is.
    var mayHaveSearchIndexes: Bool { isGenuine && isAtLeast(6, 0) }

    /// Before, nobody can list the ones of a view: https://www.mongodb.com/docs/atlas/atlas-search/view-support/
    var listsSearchIndexesOfViews: Bool { isAtLeast(8, 1) }

    /// Time series have no collection of buckets apart, and `rawData` gives access to them.
    var hasRawData: Bool { isGenuine && isAtLeast(8, 3) }

    /// Whether `insert` can leave empty timestamps as they are, instead of putting the current time: https://jira.mongodb.org/browse/SERVER-88750
    var keepsEmptyTimestamps: Bool {
        guard isGenuine, numbers[0] < 8 else { return isGenuine }
        return numbers[1] == 0 && [5: 29, 6: 17, 7: 13][numbers[0]].map { numbers[2] >= $0 } ?? false
    }
}
