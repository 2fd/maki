import DBCore
import Foundation

extension PostgresSession {
    /// The sizes wait for table locks. After this long, the list comes without them.
    private static let sizesLimit = Duration.seconds(5)

    var queries: CatalogQueries { CatalogQueries(server: server) }

    public func listDatabases() async throws -> [String] {
        try await perform { try await $0.catalog(CatalogQueries.databases).compactMap { $0.text(0) } }
    }

    public func listSchemas() async throws -> [String] {
        try await perform { try await $0.catalog(CatalogQueries.schemas).compactMap { $0.text(0) } }
    }

    public func listObjects(schema: String?) async throws -> [ObjectInfo] {
        try await perform { try await $0.objects(in: schema.map(CatalogQueries.Scope.schema) ?? .everything) }
    }

    private func objects(in scope: CatalogQueries.Scope) async throws -> [ObjectInfo] {
        var rows: [CatalogRow]?
        if queries.hasSizes { rows = try await listingWithSizes(try queries.objects(scope, withSizes: true)) }
        if rows == nil { rows = try await catalog(try queries.objects(scope, withSizes: false)) }
        return (rows ?? []).compactMap { row in
            guard let schema = row.text(0), let name = row.text(1), let kind = Self.objectKind(row.text(2)) else { return nil }
            return ObjectInfo(ref: ObjectRef(schema: schema, name: name, kind: kind), estimatedRows: row.integer(3), sizeBytes: row.integer(4),
                              comment: row.text(5))
        }
    }

    /// `nil` when the sizes took too long. The server itself gives up, and only for this query.
    private func listingWithSizes(_ query: String) async throws -> [CatalogRow]? {
        let connection = try await ready()
        // Inside a transaction of the user, a table lock would block its other statements too.
        guard connection.transaction == .idle else { return nil }
        let milliseconds = Int(Self.sizesLimit / .milliseconds(1))
        do {
            let results = try await run("BEGIN; SET LOCAL statement_timeout = \(milliseconds); \(query); COMMIT", on: connection)
            return results.dropFirst(2).first?.rows.map(CatalogRow.init)
        } catch DBError.server {
            await rollBack(connection)
            return nil
        } catch {
            await rollBack(connection)
            throw error
        }
    }

    public func describe(_ object: ObjectRef) async throws -> ObjectStructure {
        try await perform { session in
            var relation = try await session.relation(object)
            try await session.load(&relation)
            let foreignKeys = try await session.foreignKeys(of: relation)
            let ddl = try await session.definition(&relation)
            return ObjectStructure(ref: relation.ref, columns: relation.columns.map(\.info), indexes: relation.indexes.map(\.info),
                                   foreignKeys: foreignKeys, ddl: ddl, privileges: relation.ref.kind.isEditable ? try await session.privileges(on: relation.oid) : nil)
        }
    }

    /// Columns and indexes, which is enough to build filters and sorts.
    func outline(of object: ObjectRef) async throws -> ObjectStructure {
        var relation = try await relation(object)
        try await load(&relation)
        return ObjectStructure(ref: relation.ref, columns: relation.columns.map(\.info), indexes: relation.indexes.map(\.info))
    }

    /// `nil` when nobody counted yet.
    func estimatedRows(of object: ObjectRef) async throws -> Int? {
        try await catalog(try queries.objects(.object(object), withSizes: false)).first?.integer(3)
    }

    // MARK: Parts of a relation

    private func relation(_ object: ObjectRef) async throws -> Relation {
        guard let row = try await catalog(try queries.relation(object)).first, let oid = row.oid(0), let code = row.text(2),
              let kind = Self.objectKind(code) else { throw DBError.unsupported("“\(object.qualifiedName)” does not exist.") }
        return Relation(oid: oid, ref: ObjectRef(schema: row.text(1) ?? object.schema, name: object.name, kind: kind), kind: code,
                        persistence: row.text(3), options: row.text(4), partitionKey: row.text(5), partitionBound: row.text(6),
                        parents: row.text(7), comment: row.text(8))
    }

    /// Everything but the parts that only the definition needs.
    private func load(_ relation: inout Relation) async throws {
        let texts = [queries.columns(of: relation.oid), queries.constraints(of: relation.oid), queries.indexes(of: relation.oid)]
        let answers = try await catalog(texts.compactMap { $0 })
        try await setColumns(of: &relation, answers[0])
        let names = Dictionary(relation.columns.map { ($0.number, $0.info.name) }) { first, _ in first }
        setConstraints(of: &relation, answers[1], names)
        if answers.count > 2 { try await setIndexes(of: &relation, answers[2], names) }
    }

    private func setColumns(of relation: inout Relation, _ rows: [CatalogRow]) async throws {
        await learnTypes(rows.compactMap { $0.oid(3) })
        let enums = Set(rows.compactMap { $0.oid(3).flatMap { types[$0]?.enumOID } })
        var labels: [UInt32: [String]] = [:]
        if !enums.isEmpty {
            for row in try await catalog(queries.enumLabels(enums)) {
                if let type = row.oid(0), let label = row.text(1) { labels[type, default: []].append(label) }
            }
        }
        relation.columns = rows.compactMap { row in
            guard let number = row.integer(0), let name = row.text(1), let typeOID = row.oid(3) else { return nil }
            let type = types[typeOID] ?? TypeCatalog.unknown
            let value = row.text(6), identity = row.nonEmptyText(7), generated = row.nonEmptyText(8)
            let isGenerated = identity != nil || generated != nil || value.map(Self.isSequence) == true
            let info = ColumnInfo(name: name, typeName: row.text(2) ?? type.name, kind: type.kind, isNullable: !row.flag(4) && !row.flag(5),
                                  defaultValue: value, isGenerated: isGenerated, enumValues: type.enumOID.flatMap { labels[$0] } ?? [],
                                  comment: row.text(10))
            return Relation.Column(number: number, info: info, isNotNull: row.flag(4), identity: identity, generated: generated, collation: row.text(9))
        }
    }

    private func setConstraints(of relation: inout Relation, _ rows: [CatalogRow], _ names: [Int: String]) {
        relation.constraints = rows.compactMap { row in
            guard let name = row.text(0), let kind = row.text(1), let definition = row.text(9) else { return nil }
            let target = row.oid(3).flatMap { oid in
                row.text(5).map { (oid, ObjectRef(schema: row.text(4), name: $0), row.integers(6)) }
            }
            return Relation.Constraint(name: name, kind: kind, columns: row.integers(2), target: target, onUpdate: Self.action(row.text(7)),
                                       onDelete: Self.action(row.text(8)), definition: definition, index: row.oid(10))
        }
        let key = relation.constraints.first { $0.kind == "p" }?.columns ?? []
        // A key with a column that the user cannot see, as in CockroachDB, does not identify what is on screen.
        guard key.allSatisfy({ names[$0] != nil }) else { return }
        for index in relation.columns.indices where key.contains(relation.columns[index].number) {
            relation.columns[index].info.isPrimaryKey = true
        }
    }

    private func setIndexes(of relation: inout Relation, _ rows: [CatalogRow], _ names: [Int: String]) async throws {
        let expressions: [(index: UInt32, position: Int)] = rows.flatMap { row in
            row.oid(0).map { oid in Self.keyColumns(row).enumerated().filter { $1 == 0 }.map { (oid, $0.offset + 1) } } ?? []
        }
        var texts: [String?] = []
        if !expressions.isEmpty { texts = try await catalog(queries.indexExpressions(expressions)).first?.values.map(\.displayText).reversed() ?? [] }
        relation.indexes = rows.compactMap { row in
            guard let oid = row.oid(0), let name = row.text(1) else { return nil }
            let columns = Self.keyColumns(row).map { ($0 == 0 ? texts.popLast() ?? nil : names[$0]) ?? "?" }
            let info = IndexInfo(name: name, columns: columns, isUnique: row.flag(2), isPrimary: row.flag(3), method: row.text(4), predicate: row.text(5))
            return Relation.Index(oid: oid, info: info, definition: row.text(8) ?? "")
        }
    }

    /// Without the columns that `INCLUDE` adds, which are not part of the key.
    private static func keyColumns(_ row: CatalogRow) -> ArraySlice<Int> { row.integers(6).prefix(max(0, row.integer(7) ?? .max)) }

    private func foreignKeys(of relation: Relation) async throws -> [ForeignKeyInfo] {
        let constraints = relation.constraints.filter { $0.kind == "f" }
        let targets = Set(constraints.compactMap { $0.target?.oid })
        guard !targets.isEmpty else { return [] }
        var targetNames: [UInt32: [Int: String]] = [:]
        for row in try await catalog(queries.columnNames(of: targets)) {
            if let oid = row.oid(0), let number = row.integer(1) { targetNames[oid, default: [:]][number] = row.text(2) }
        }
        let names = Dictionary(relation.columns.map { ($0.number, $0.info.name) }) { first, _ in first }
        return constraints.compactMap { constraint in
            guard let target = constraint.target else { return nil }
            return ForeignKeyInfo(name: constraint.name, columns: constraint.columns.compactMap { names[$0] }, target: target.ref,
                                  targetColumns: target.columns.compactMap { targetNames[target.oid]?[$0] },
                                  onUpdate: constraint.onUpdate, onDelete: constraint.onDelete)
        }
    }

    private func definition(_ relation: inout Relation) async throws -> String? {
        if server.family == .cockroach {
            let name = SQLDialect.postgres.quotedName(of: relation.ref)
            return try await catalog("SHOW CREATE \(name)").first?.text(1)
        }
        if relation.kind == "v" || relation.kind == "m" {
            relation.viewDefinition = try await catalog(queries.viewDefinition(of: relation.oid)).first?.text(0)
            // Redshift views without schema binding have none.
            guard relation.viewDefinition != nil else { return nil }
        }
        if relation.kind == "f" { try await setForeignOptions(of: &relation) }
        // From PostgreSQL 17 on, a partition gets the identity of its parent when it is attached, and a table with one of its own is refused.
        if relation.partitionBound != nil, server.family == .postgres, server.major >= 17 {
            for index in relation.columns.indices { relation.columns[index].identity = nil }
        }
        return try relation.definition()
    }

    private func setForeignOptions(of relation: inout Relation) async throws {
        let answers = try await catalog([queries.foreignTable(relation.oid), queries.foreignColumnOptions(of: relation.oid)])
        let option = { (row: CatalogRow) in
            try row.text(1).map { (name: $0, value: try SQLDialect.postgres.textLiteral(row.text(2) ?? "")) }
        }
        relation.foreignServer = answers[0].first?.text(0)
        relation.foreignOptions = try answers[0].compactMap(option)
        let ofColumns = Dictionary(grouping: answers[1]) { $0.integer(0) }
        for index in relation.columns.indices {
            relation.columns[index].foreignOptions = try (ofColumns[relation.columns[index].number] ?? []).compactMap(option)
        }
    }

    /// Reads from the catalog. Read-only sessions do not need a transaction for it: the text has nothing from the user but names.
    func catalog(_ query: String) async throws -> [CatalogRow] { try await catalog([query])[0] }

    /// One answer for each query, in a single round trip.
    private func catalog(_ queries: [String]) async throws -> [[CatalogRow]] {
        let connection = try await ready()
        let results = try await protectingTransaction(on: connection) { try await run(queries.joined(separator: ";\n"), on: connection) }
        guard results.count == queries.count else { throw DBError.protocolViolation("The server did not answer a query on its catalog.") }
        return results.map { $0.rows.map(CatalogRow.init) }
    }

    // MARK: Codes of the catalog

    private static func objectKind(_ code: String?) -> ObjectKind? {
        switch code {
        case "r", "p": .table
        case "v": .view
        case "m": .materializedView
        case "f": .foreignTable
        default: nil
        }
    }

    private static func action(_ code: String?) -> String? {
        switch code {
        case "a": "NO ACTION"
        case "r": "RESTRICT"
        case "c": "CASCADE"
        case "n": "SET NULL"
        case "d": "SET DEFAULT"
        default: nil
        }
    }

    /// Defaults of `serial` columns, and what CockroachDB and Redshift use for the same purpose.
    private static func isSequence(_ expression: String) -> Bool {
        ["nextval(", "unique_rowid(", "\"identity\"(", "default_identity("].contains { expression.hasPrefix($0) }
    }
}

private extension CatalogRow {
    /// The catalog writes “none” as an empty string in columns of type `"char"`.
    func nonEmptyText(_ index: Int) -> String? { text(index).flatMap { $0.isEmpty ? nil : $0 } }
}
