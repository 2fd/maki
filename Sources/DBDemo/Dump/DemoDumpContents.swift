import DBCore
import Foundation

/// The demo data as a dump in one format: what goes in the file, and what the file says about itself.
///
/// SQL files have the statements that would create the data, although no server ever ran them. The others only start as the real format
/// does, so that they are recognized: `pg_restore` and `mongorestore` cannot read them.
struct DemoDumpContents: Sendable {
    /// One for each step, never empty.
    let chunks: [Data]
    let inspection: DumpInspection
    /// Rows, documents or keys. `nil` for PostgreSQL, because `pg_dump` does not say.
    let items: Int?

    /// A Redis dump has no objects to go one by one.
    static let redisSteps = 5
    static let postgresMagic = Data("PGDMP".utf8)
    static let mongoMagic = Data([0x6D, 0xE2, 0x99, 0x81])

    /// `database` is `nil` for the main one of the demo data.
    init(_ request: DumpRequest, engine: Engine, database: String? = nil) throws {
        let chunks: [Data], objects: [String], count: Int
        switch request.format {
        case .postgresCustom, .sql:
            guard let dialect = SQLDialect(engine: engine) else { throw DBError.unsupported("\(engine.displayName) has no SQL dumps.") }
            let parts = try Self.tables(request, dialect: dialect)
            chunks = Self.framed(parts.map(\.data), format: request.format, dialect: dialect)
            (objects, count) = (parts.map(\.name), parts.reduce(0) { $0 + $1.rows })
        case .mongoArchive:
            let parts = try Self.collections(request)
            chunks = [Self.mongoMagic + parts[0].data] + parts.dropFirst().map(\.data)
            (objects, count) = (parts.map(\.name), parts.reduce(0) { $0 + $1.rows })
        case .redisKeys:
            guard request.objects == nil else { throw DBError.unsupported("A Redis dump always has every key.") }
            (chunks, count) = try Self.keys()
            objects = []
        }
        let server = ServerInfo.demo(engine)
        self.chunks = chunks
        items = engine == .postgres ? nil : count
        let hasOnlyRows = SQLDialect(engine: engine) != nil && request.content == .dataOnly
        inspection = DumpInspection(format: request.format, engine: engine, source: "\(server.product) \(server.version)",
                                    database: database ?? (engine == .redis ? "0" : "shop"), objects: objects, items: engine == .redis ? count : nil,
                                    warnings: hasOnlyRows && request.format == .sql ? [Self.warning(aboutRowsOf: objects)] : [],
                                    canReplace: engine != .postgres || (request.format == .postgresCustom && !hasOnlyRows), addsRows: hasOnlyRows)
    }

    /// As `SQLScriptInspector` says it.
    private static func warning(aboutRowsOf tables: [String]) -> String {
        let isOne = tables.count == 1, names = isOne ? tables[0] : tables.dropLast().joined(separator: ", ") + " and " + (tables.last ?? "")
        return """
            The file has rows for \(names) but does not create \(isOne ? "it" : "them"). They are added to the ones that the \
            \(isOne ? "table already has, and its" : "tables already have, and their") triggers run.
            """
    }

    private typealias Part = (name: String, rows: Int, data: Data)

    private static let nothingToDump = DBError.unsupported("There is nothing to dump: choose at least one object that has data.")

    // MARK: SQL

    private static func tables(_ request: DumpRequest, dialect: SQLDialect) throws -> [Part] {
        let shop = DemoShop.database(dialect), hasStructure = request.content != .dataOnly
        // In the order of the database, where a table goes after the ones that it references.
        let chosen = try request.objects.map { Set(try $0.map(shop.index)).sorted() } ?? Array(shop.tables.indices)
        let parts = try chosen.map { shop.tables[$0] }.filter { hasStructure || $0.view == nil }.map { table in
            let rows = request.content == .structureOnly ? [] : table.rows
            let schema = table.ref.schema.flatMap { $0 == "public" ? nil : "CREATE SCHEMA IF NOT EXISTS \(dialect.quotedIdentifier($0));" }
            let structure = hasStructure ? [schema, DemoDDL(dialect: dialect).statement(for: table)] : []
            let sections = structure + [try data(rows, of: table, dialect: dialect)]
            return (name: table.ref.qualifiedName, rows: rows.count, data: Data(sections.compactMap { $0.map { $0 + "\n\n" } }.joined().utf8))
        }
        guard !parts.isEmpty else { throw nothingToDump }
        return parts
    }

    private static func data(_ rows: [ResultRow], of table: DemoTable, dialect: SQLDialect) throws -> String? {
        guard !rows.isEmpty else { return nil }
        let name = dialect.quotedName(of: table.ref)
        let columns = table.columnInfos.map { dialect.quotedIdentifier($0.name) }.joined(separator: ", ")
        switch dialect {
        case .postgres:
            let lines = rows.map { $0.map(copyText).joined(separator: "\t") + "\n" }
            return "COPY \(name) (\(columns)) FROM stdin;\n\(lines.joined())\\."
        case .mysql:
            let values = try rows.map { row in
                "(" + (try zip(row, table.columnInfos).map { try dialect.literal($0, typeName: $1.typeName, kind: $1.kind) }).joined(separator: ",") + ")"
            }
            return "INSERT INTO \(name) (\(columns)) VALUES\n\(values.joined(separator: ",\n"));"
        }
    }

    /// The text format of `COPY`.
    private static func copyText(_ value: DBValue) -> String {
        switch value {
        case .null: "\\N"
        case .bool(let flag): flag ? "t" : "f"
        case .bytes: "\\\\x\(value.displayText?.dropFirst(2) ?? "")"
        default:
            [("\\", "\\\\"), ("\t", "\\t"), ("\n", "\\n"), ("\r", "\\r")]
                .reduce(value.displayText ?? "") { $0.replacing($1.0, with: $1.1) }
        }
    }

    /// Adds what goes before the first table and after the last one.
    private static func framed(_ parts: [Data], format: DumpFormat, dialect: SQLDialect) -> [Data] {
        let version = ServerInfo.demo(dialect == .postgres ? .postgres : .mysql).version
        let start: String, end: String
        switch dialect {
        case .postgres:
            start = """
                --
                -- PostgreSQL database dump
                --

                -- Dumped from database version \(version)
                -- Dumped by pg_dump version \(version)

                SET client_encoding = 'UTF8';
                SET standard_conforming_strings = on;


                """
            end = "--\n-- PostgreSQL database dump complete\n--\n"
        case .mysql:
            start = """
                -- MySQL dump 10.13  Distrib \(version)
                -- Server version \(version)

                SET NAMES utf8mb4;
                SET FOREIGN_KEY_CHECKS = 0;


                """
            end = "SET FOREIGN_KEY_CHECKS = 1;\n\n-- Dump completed on \(DemoClock.text(DemoClock.now))\n"
        }
        // Version 1.16 of the format, with integers of 4 bytes and offsets of 8.
        let header = format == .postgresCustom ? postgresMagic + [1, 16, 0, 4, 8, 1] : Data()
        var chunks = parts
        chunks[0] = header + Data(start.utf8) + chunks[0]
        chunks[chunks.count - 1] += Data(end.utf8)
        return chunks
    }

    // MARK: Documents and keys

    private static func collections(_ request: DumpRequest) throws -> [Part] {
        struct Metadata: Encodable { let collection: String, indexes: [String] }
        let store = DemoCollections.store()
        let chosen = try request.objects.map { Set(try $0.map { try store.structure(of: $0).ref.name }) }
        let parts = try store.collections.filter { chosen?.contains($0.name) ?? true }.map { collection in
            let documents = request.content == .structureOnly ? [] : collection.documents.map(\.text)
            let indexes = request.content == .dataOnly ? [] : collection.indexes.map(\.name)
            return (name: collection.name, rows: documents.count,
                    data: try line(Metadata(collection: collection.name, indexes: indexes)) + Data(documents.map { $0 + "\n" }.joined().utf8))
        }
        guard !parts.isEmpty else { throw nothingToDump }
        return parts
    }

    private static func keys() throws -> (chunks: [Data], count: Int) {
        struct Header: Encodable { let format = "redisdump", version = 1, source = ServerInfo.demo(.redis).version }
        struct Key: Encodable { let key: Data, ttl: Int64?, value: Data }
        var random = SeededGenerator(seed: 6_380)
        let entries = DemoKeys.redis().entries.sorted { $0.key.lexicographicallyPrecedes($1.key) }
        // A serialized value is opaque, so any bytes will do.
        let lines = try entries.map { try line(Key(key: $0.key, ttl: $0.value.ttl.map { $0.components.seconds * 1_000 }, value: Data(random.bytes(32)))) }
        var chunks = (0..<redisSteps).map { step in
            lines[(lines.count * step / redisSteps)..<(lines.count * (step + 1) / redisSteps)].reduce(Data(), +)
        }
        chunks[0] = try line(Header()) + chunks[0]
        return (chunks, lines.count)
    }

    private static func line(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value) + Data("\n".utf8)
    }
}
