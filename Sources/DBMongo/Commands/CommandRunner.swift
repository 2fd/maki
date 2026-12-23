import DBCore
import DBLanguage
import Foundation

/// Runs commands and turns their replies into results.
struct CommandRunner: Sendable {
    let operation: MongoLink.Operation
    let database: String

    /// Commands that accept `maxTimeMS` in every supported server. The others are only limited by this client.
    private static let timeLimited: Set<String> = [
        "find", "aggregate", "count", "distinct", "insert", "update", "delete", "findAndModify", "listCollections", "listIndexes", "listDatabases",
    ]
    /// The ones of them that also do in Data Federation, whose other commands take fewer options than the ones of a server:
    /// https://www.mongodb.com/docs/atlas/data-federation/supported-unsupported/query-write-op-commands/
    private static let timeLimitedInFederation: Set<String> = ["find", "aggregate"]
    private static let cleanupTimeout = Duration.seconds(5)

    /// Runs what the user wrote. Only options about transport are added (RO-7).
    func run(_ command: MongoCommand, rowLimit: Int?) async throws -> ResultSet {
        let start = ContinuousClock.now
        let database = command.requiresAdminDatabase ? "admin" : database
        let effect: MongoLink.Effect = ReadOnlyGuard.violation(in: command.body) == nil ? .read : .write
        // The only document of a count is not a row of the user.
        let rowLimit = command.kind == .countDocuments ? nil : rowLimit.map { min(max($0, 0), Int(Int32.max) - 1) }
        let body = withLimits(command.body, rowLimit: rowLimit)
        let reply = try await operation.call(body, database: database, .first, effect)
        var result = if let cursor = Cursor(reply) {
            try await grid(of: cursor, database: database, rowLimit: rowLimit, isEndless: Self.isEndless(body), effect)
        } else {
            try CommandResult.interpret(reply, of: command, rowLimit: rowLimit)
        }
        if command.kind == .countDocuments { result = CommandResult.count(result.rows.first?.last ?? .int(0)) }
        result.duration = start.duration(to: .now)
        return result
    }

    /// Runs a command of the app that returns documents.
    func documents(_ body: MongoDocument) async throws -> ResultSet {
        let start = ContinuousClock.now
        var result = try await grid(of: try await open(body), database: database, rowLimit: nil, isEndless: false, .harmless)
        result.duration = start.duration(to: .now)
        return result
    }

    /// Hands over the documents one by one, for commands of the app whose documents are not a result.
    func forEachDocument(_ body: MongoDocument, _ receive: (MongoDocument) -> Void) async throws {
        _ = try await stream(try await open(body), database: database, rowLimit: nil, isEndless: false, .harmless) { document in
            receive(document)
            return true
        }
    }

    /// Hands over the documents of a read of the app as they travel, batch by batch. The last batch may be empty.
    /// - Parameters:
    ///   - session: The value of `lsid`. A cursor only answers to the session that opened it.
    ///   - receive: Gets what the cursor says about itself too.
    func forEachBatch(_ body: MongoDocument, session: MongoValue? = nil, _ receive: (RawDocuments, _ cursor: MongoDocument) throws -> Void) async throws {
        var command = body, step = MongoLink.Step.first
        command["lsid"] = session
        var open: Cursor?
        do {
            while true {
                let reply = try await operation.read(command, database: database, step)
                guard let details = reply.document["cursor"]?.documentValue, let id = details["id"]?.integerValue else { throw Self.malformedCursor }
                let cursor = Cursor(id: id, namespace: open?.namespace ?? details["ns"]?.stringValue ?? "")
                open = cursor
                try receive(reply.batch, details)
                guard id != 0 else { return }
                command = ["getMore": .int64(id), "collection": .string(cursor.collection)]
                command["lsid"] = session
                step = .next
            }
        } catch {
            if let open { await close(open, collection: open.collection, database: database) }
            throw error
        }
    }

    private func open(_ body: MongoDocument) async throws -> Cursor {
        guard let cursor = Cursor(try await operation.call(body, database: database, .first, .harmless)) else { throw Self.malformedCursor }
        return cursor
    }

    // MARK: Limits

    private func withLimits(_ body: MongoDocument, rowLimit: Int?) -> MongoDocument {
        var body = body
        if let rowLimit {
            // One more than the limit tells whether the result is complete.
            let size = MongoValue.int32(Int32(clamping: rowLimit + 1))
            if body.first?.key == "find", body["batchSize"] == nil, body["singleBatch"] == nil {
                body["batchSize"] = size
            } else if body.first?.key == "aggregate", var cursor = body["cursor"]?.documentValue, cursor["batchSize"] == nil {
                cursor["batchSize"] = size
                body["cursor"] = .document(cursor)
            }
        }
        let timeLimited = operation.product == .dataFederation ? Self.timeLimitedInFederation : Self.timeLimited
        if let limit = operation.maxTimeMS, let name = body.first?.key, timeLimited.contains(name), body["maxTimeMS"] == nil { body["maxTimeMS"] = limit }
        return body
    }

    /// These cursors stay open and would wait for new documents forever.
    private static func isEndless(_ body: MongoDocument) -> Bool {
        body["tailable"] == .bool(true) || body["pipeline"]?.arrayValue?.first?.documentValue?.first?.key == "$changeStream"
    }

    // MARK: Cursors
    // https://github.com/mongodb/specifications/blob/master/source/find_getmore_killcursors_commands/find_getmore_killcursors_commands.md

    private struct Cursor {
        let id: Int64
        let namespace: String
        let batch: [MongoValue]

        /// `nil` when the reply has no cursor.
        init?(_ reply: MongoDocument, batch name: String = "firstBatch") {
            guard let cursor = reply["cursor"]?.documentValue, let id = cursor["id"]?.integerValue, let batch = cursor[name]?.arrayValue else { return nil }
            self.id = id
            self.batch = batch
            namespace = cursor["ns"]?.stringValue ?? ""
        }

        /// A cursor whose documents go another way.
        init(id: Int64, namespace: String) {
            self.id = id
            self.namespace = namespace
            batch = []
        }

        /// The namespace without the database, whose name has no dots.
        var collection: String { namespace.split(separator: ".", maxSplits: 1).last.map(String.init) ?? namespace }
    }

    private static let malformedCursor = DBError.protocolViolation("The server sent a malformed cursor.")

    private func grid(of cursor: Cursor, database: String, rowLimit: Int?, isEndless: Bool, _ effect: MongoLink.Effect) async throws -> ResultSet {
        var grid = DocumentGrid()
        let isTruncated = try await stream(cursor, database: database, rowLimit: rowLimit, isEndless: isEndless, effect) { document in
            guard rowLimit.map({ grid.rows.count < $0 }) ?? true else { return false }
            grid.append(document)
            return true
        }
        var result = grid.result()
        result.isTruncated = isTruncated
        if isEndless { result.notices.append("This cursor never ends. These are the documents that it had.") }
        return result
    }

    /// Reads batch by batch until `receive` returns false.
    /// - Returns: True when there were more documents.
    private func stream(_ first: Cursor, database: String, rowLimit: Int?, isEndless: Bool, _ effect: MongoLink.Effect,
                        _ receive: (MongoDocument) -> Bool) async throws -> Bool {
        var cursor = first
        var received = 0
        do {
            while true {
                for value in cursor.batch {
                    guard let document = value.documentValue else { throw Self.malformedCursor }
                    guard receive(document) else {
                        await close(cursor, collection: first.collection, database: database)
                        return true
                    }
                    received += 1
                }
                guard cursor.id != 0 else { return false }
                if isEndless {
                    await close(cursor, collection: first.collection, database: database)
                    return false
                }
                var command: MongoDocument = ["getMore": .int64(cursor.id), "collection": .string(first.collection)]
                if let rowLimit { command["batchSize"] = .int32(Int32(clamping: rowLimit - received + 1)) }
                guard let next = Cursor(try await operation.call(command, database: database, .next, effect), batch: "nextBatch") else {
                    throw Self.malformedCursor
                }
                cursor = next
            }
        } catch {
            await close(cursor, collection: first.collection, database: database)
            throw error
        }
    }

    /// Best effort: servers drop abandoned cursors after some minutes.
    private func close(_ cursor: Cursor, collection: String, database: String) async {
        guard cursor.id != 0 else { return }
        _ = try? await operation.call(["killCursors": .string(collection), "cursors": [.int64(cursor.id)]], database: database,
                                      .always(within: Self.cleanupTimeout), .harmless)
    }
}
