import DBCore
import DBLanguage
import DBNet
import Foundation
import Testing
@testable import DBMongo

/// Against the server of `MAKISQL_TEST_MONGODB_URL`, whose user must be able to write in its database. Every test uses its own
/// collection and drops it.
@Suite(.enabled(if: RealServer.url != nil, "set MAKISQL_TEST_MONGODB_URL to run them"), .timeLimit(.minutes(1)))
struct RealServerTests {
    private func withCollection(_ test: (MongoSession, ObjectRef) async throws -> Void) async throws {
        let session = try await RealServer.connect()
        let object = ObjectRef(name: "dbq_test_\(UUID().uuidString.prefix(8).lowercased())", kind: .collection)
        do {
            _ = try await session.execute("db.runCommand({create: '\(object.name)'})", options: ExecuteOptions())
            try await test(session, object)
        } catch {
            _ = try? await session.execute("db.runCommand({drop: '\(object.name)'})", options: ExecuteOptions())
            throw error
        }
        _ = try await session.execute("db.runCommand({drop: '\(object.name)'})", options: ExecuteOptions())
        await session.close()
    }

    @Test func connects() async throws {
        let session = try await RealServer.connect()
        #expect(await session.serverInfo.version != "unknown")
        try await session.ping()
        _ = try await session.listDatabases()
        await session.close()
        #expect(await !session.isAlive)
    }

    @Test func wrongPassword() async throws {
        var config = try await RealServer.config()
        guard config.username != nil else { return }
        config.password = "wrong-\(UUID().uuidString)"
        #expect(await failure { try await RealServer.connect(config) }?.kind == .authentication)
    }

    /// Every type survives the server.
    @Test func types() async throws {
        try await withCollection { session, object in
            let document: MongoDocument = [
                "_id": 1, "double": .double(5), "string": "é ☆ \u{1F600}", "document": ["a": ["b": [1, .null]]], "binary": .binary(Data([0, 255]), subtype: 0),
                "uuid": .binary(Data((0..<16).map { UInt8($0) }), subtype: 4), "oid": .objectID(.generate()), "bool": true, "date": .date(milliseconds: -1),
                "null": .null, "regex": .regex(pattern: "^a/", options: "im"), "code": .javascript("f()"), "timestamp": .timestamp(seconds: 7, increment: 8),
                "long": .int64(5), "decimal": .decimal128(try #require(MongoDecimal128("1.50"))), "min": .minKey, "max": .maxKey,
            ]
            try await session.apply(ChangeSet(object: object, columns: [], changes: [.insertDocument(json: document.extendedJSON(.canonical))]))
            let result = try #require(try await session.execute("db.\(object.name).find()", options: ExecuteOptions()).first)
            #expect(try MongoDocument(extendedJSON: try #require(result.documents?.first)) == document)
            #expect(result.columns.first?.name == "_id")
            let structure = try await session.describe(object)
            #expect(structure.columns.map(\.name) == document.map(\.key) && structure.indexes.map(\.name) == ["_id_"])
        }
    }

    @Test func browsesAndCutsResults() async throws {
        try await withCollection { session, object in
            let rows = (0..<500).map { "{_id: \($0), group: \($0 % 5), name: 'name \($0)'}" }.joined(separator: ",")
            let inserted = try await session.execute("db.\(object.name).insertMany([\(rows)])", options: ExecuteOptions())
            #expect(inserted.first?.affectedRows == 500)

            let cut = try #require(try await session.execute("db.\(object.name).find()", options: ExecuteOptions(rowLimit: 120)).first)
            #expect(cut.rows.count == 120 && cut.isTruncated)
            #expect(try await session.execute("db.\(object.name).find()", options: ExecuteOptions()).first?.rows.count == 500)

            let filter = RowFilter.conditions([FilterCondition(column: "group", op: .equals, value: "3"),
                                               FilterCondition(column: "name", op: .startsWith, value: "NAME 1")], matchAll: true)
            let page = try await session.browse(BrowseRequest(object: object, filter: filter, sort: [SortOrder(column: "_id", ascending: false)], limit: 3))
            #expect(page.rows.map(\.first) == [.int(198), .int(193), .int(188)])
            #expect(try await session.count(object, filter: filter).value == 22)
            #expect(try await session.count(object, filter: .none).value == 500)
            #expect(try await session.listObjects(schema: nil).contains { $0.ref == object })
        }
    }

    @Test func editsAllOrNothing() async throws {
        try await withCollection { session, object in
            func apply(_ changes: [RowChange]) async throws { try await session.apply(ChangeSet(object: object, columns: [], changes: changes)) }
            try await apply([.insertDocument(json: #"{"_id": 1, "n": {"$numberLong": "5"}}"#)])
            try await apply([.replaceDocument(identity: ["_id": .json("1")], json: #"{"_id": 1, "n": {"$numberLong": "6"}, "x": 1}"#), .insertDocument(json: #"{"_id": 2}"#)])
            let error = await failure { try await apply([.delete(identity: ["_id": .json("1")]), .delete(identity: ["_id": .json("99")])]) }
            #expect(error?.kind == .conflict)
            let left = try await session.count(object, filter: .raw("{_id: {$gt: 0}}")).value
            #expect(left == (error?.message.contains("Nothing was saved") == true ? 2 : 1))
        }
    }

    @Test func cancels() async throws {
        try await withCollection { session, object in
            _ = try await session.execute("db.\(object.name).insertMany([\((0..<2000).map { "{_id: \($0)}" }.joined(separator: ","))])", options: ExecuteOptions())
            // A product of the collection with itself, three times, takes minutes.
            let join = "{$lookup: {from: '\(object.name)', pipeline: [], as: 'x'}}, {$unwind: '$x'}"
            let slow = "db.\(object.name).aggregate([\(join), \(join), {$group: {_id: null, n: {$sum: 1}}}])"
            let query = Task { await failure { try await session.execute(slow, options: ExecuteOptions()) } }
            try await Task.sleep(for: .seconds(1))
            let start = ContinuousClock.now
            await session.cancel()
            #expect(await query.value == .cancelled)
            #expect(start.duration(to: .now) < .seconds(11))
            #expect(await failure { try await session.execute(slow, options: ExecuteOptions(timeout: .seconds(1))) }?.kind == .timeout)
            try await session.ping()
        }
    }

    @Test func dumpsAndRestores() async throws {
        try await withCollection { session, object in
            let rows = (0..<3000).map { "{_id: \($0), at: ISODate('2024-01-01'), price: NumberDecimal('1.\($0)')}" }.joined(separator: ",")
            _ = try await session.execute("db.\(object.name).insertMany([\(rows)])", options: ExecuteOptions())
            _ = try await session.execute("db.runCommand({createIndexes: '\(object.name)', indexes: [{key: {at: -1}, name: 'at_-1'}]})", options: ExecuteOptions())
            let file = try ScratchFile(), reader = try await RealServer.connect(purpose: .interactive(readOnly: true))
            let copied = try await reader.dump(DumpRequest(format: .mongoArchive, objects: [object]), to: DumpWriter(file.descriptor)) { _ in }
            await reader.close()
            #expect(copied.objects == 1 && copied.items == 3000)

            let inspection = try MongoArchive.inspect(try file.reader)
            #expect(inspection.objects == [object.name])
            _ = try await session.execute("db.\(object.name).deleteMany({_id: {$gte: 10}})", options: ExecuteOptions())
            let added = try await session.restore(inspection, from: try file.reader, options: RestoreOptions()) { _ in }
            #expect(added.items == 2990 && added.warnings.contains { $0.hasPrefix("10 documents") })
            let replaced = try await session.restore(inspection, from: try file.reader, options: RestoreOptions(replacesExisting: true)) { _ in }
            #expect(replaced.items == 3000 && replaced.warnings.isEmpty)
            #expect(try await session.count(object, filter: .none).value == 3000)
            #expect(try await session.describe(object).indexes.map(\.name) == ["_id_", "at_-1"])
        }
    }

    @Test func errorsAndReadOnly() async throws {
        try await withCollection { session, object in
            guard case .server(let error)? = await failure({ try await session.execute("db.\(object.name).find({$bad: 1})", options: ExecuteOptions()) }) else {
                Issue.record("wrong error")
                return
            }
            #expect(error.code == "BadValue" && !error.message.isEmpty)
            _ = try await session.execute("db.\(object.name).insertOne({_id: 1})", options: ExecuteOptions())
            guard case .server(let duplicate)? = await failure({ try await session.execute("db.\(object.name).insertOne({_id: 1})", options: ExecuteOptions()) }) else {
                Issue.record("wrong error")
                return
            }
            #expect(duplicate.code == "DuplicateKey")

            let reader = try await RealServer.connect(purpose: .agent(readOnly: true))
            #expect(try await reader.execute("db.\(object.name).find()", options: ExecuteOptions()).first?.rows.count == 1)
            for text in ["insertOne({})", "deleteMany({})", "aggregate([{$out: 'x'}])", "find({$where: '1'})"] {
                #expect(await failure { try await reader.execute("db.\(object.name).\(text)", options: ExecuteOptions()) }?.kind == .unsupported)
            }
            await reader.close()
        }
    }
}

enum RealServer {
    static let url = ProcessInfo.processInfo.environment["MAKISQL_TEST_MONGODB_URL"].flatMap { $0.isEmpty ? nil : $0 }

    static func config() async throws -> ConnectionConfig {
        let config = try ConnectionStringParser.parse(url ?? "").config
        guard config.usesSRV else { return config }
        async let srv = DNSResolver.srv(MongoTopology.srvRecordName(for: config))
        async let txt = DNSResolver.txt(try #require(config.primaryHost).host)
        return try MongoTopology.resolve(config, srv: try await srv, txt: try await txt)
    }

    static func connect(_ config: ConnectionConfig? = nil, purpose: SessionPurpose = .interactive(readOnly: false)) async throws -> MongoSession {
        let config = if let config { config } else { try await Self.config() }
        let host = try await MongoTopology.selectServer(for: config, purpose: purpose, connectTimeout: .seconds(15))
        return try await MongoSession.connect(config: config, purpose: purpose, endpoint: host, tlsServerName: host.host, connectTimeout: .seconds(15))
    }
}
