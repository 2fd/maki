import DBCore

/// Queries on `pg_catalog`, adapted to what each server has. Every name is qualified, so that nothing in the user's
/// `search_path` can take the place of the catalog.
struct CatalogQueries {
    let server: ServerIdentity

    private var isPostgres: Bool { server.family == .postgres }
    private func since(_ major: Int, _ expression: String, otherwise: String = "NULL") -> String {
        isPostgres && server.major >= major ? expression : otherwise
    }

    // MARK: Databases, schemas and objects

    static let databases = "SELECT d.datname FROM pg_catalog.pg_database d WHERE d.datallowconn AND NOT d.datistemplate ORDER BY d.datname"

    static let isUserSchema = "n.nspname !~ '^pg_' AND n.nspname NOT IN ('information_schema', 'crdb_internal')"

    static let schemas = "SELECT n.nspname FROM pg_catalog.pg_namespace n WHERE \(isUserSchema) ORDER BY n.nspname"

    enum Scope {
        case everything
        case schema(String)
        case object(ObjectRef)
    }

    var hasSizes: Bool { isPostgres }

    /// Schema, name, kind, estimated rows, size, comment. The sizes wait for whoever holds an exclusive lock on a table.
    func objects(_ scope: Scope, withSizes: Bool) throws -> String {
        let hasPartitions = isPostgres && server.major >= 10
        let size = { (oid: String) in withSizes ? "pg_catalog.pg_total_relation_size(\(oid))" : "NULL::bigint" }
        // A table never analyzed has -1. Before PostgreSQL 14 it had 0, like an empty one.
        let isCounted = since(14, "c.reltuples >= 0", otherwise: "(c.reltuples > 0 OR c.reltuples = 0 AND c.relpages > 0)")
        let ownRows = "CASE WHEN c.relkind IN ('r', 'm', 'f') AND \(isCounted) THEN c.reltuples::bigint END"
        let ownSize = "CASE WHEN c.relkind IN ('r', 'm') THEN \(size("c.oid")) END"
        // Partitioned tables store nothing: their numbers are the sum of the partitions, at any depth.
        let partitions = """
            WITH RECURSIVE parts (root, child) AS (
              SELECT i.inhparent, i.inhrelid FROM pg_catalog.pg_inherits i JOIN pg_catalog.pg_class p ON p.oid = i.inhparent WHERE p.relkind = 'p'
              UNION ALL
              SELECT parts.root, i.inhrelid FROM parts JOIN pg_catalog.pg_inherits i ON i.inhparent = parts.child
            ), totals AS (
              SELECT parts.root, sum(CASE WHEN c.reltuples > 0 THEN c.reltuples END)::bigint AS tuples, sum(\(size("c.oid")))::bigint AS bytes
              FROM parts JOIN pg_catalog.pg_class c ON c.oid = parts.child WHERE c.relkind <> 'p' GROUP BY parts.root
            )

            """
        return """
            \(hasPartitions ? partitions : "")SELECT n.nspname, c.relname, c.relkind,
              \(hasPartitions ? "coalesce(totals.tuples, \(ownRows))" : ownRows),
              \(hasPartitions ? "coalesce(totals.bytes, \(ownSize))" : ownSize),
              pg_catalog.obj_description(c.oid, 'pg_class')
            FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            \(hasPartitions ? "LEFT JOIN totals ON totals.root = c.oid" : "")
            WHERE \(Self.isObject) AND \(try condition(scope))
            ORDER BY n.nspname, c.relname
            """
    }

    static let isObject = "c.relkind IN ('r', 'p', 'v', 'm', 'f')"

    func condition(_ scope: Scope) throws -> String {
        let quote = SQLDialect.postgres.textLiteral
        switch scope {
        case .everything: return Self.isUserSchema
        case .schema(let name): return "n.nspname = \(try quote(name))"
        case .object(let ref):
            let schema = try ref.schema.map { "n.nspname = \(try quote($0))" } ?? "pg_catalog.pg_table_is_visible(c.oid)"
            return "\(schema) AND c.relname = \(try quote(ref.name))"
        }
    }

    // MARK: One object

    /// OID, schema, kind, persistence, storage options, partition key, partition bound, parents, comment.
    func relation(_ ref: ObjectRef) throws -> String {
        let parents = """
            (SELECT pg_catalog.string_agg(pg_catalog.quote_ident(pn.nspname) || '.' || pg_catalog.quote_ident(p.relname), ', ' ORDER BY i.inhseqno) \
            FROM pg_catalog.pg_inherits i JOIN pg_catalog.pg_class p ON p.oid = i.inhparent \
            JOIN pg_catalog.pg_namespace pn ON pn.oid = p.relnamespace WHERE i.inhrelid = c.oid)
            """
        return """
            SELECT c.oid, n.nspname, c.relkind, \(since(9, "c.relpersistence")), \(since(9, "pg_catalog.array_to_string(c.reloptions, ', ')")),
              \(since(10, "CASE WHEN c.relkind = 'p' THEN pg_catalog.pg_get_partkeydef(c.oid) END")),
              \(since(10, "CASE WHEN c.relispartition THEN pg_catalog.pg_get_expr(c.relpartbound, c.oid) END")),
              \(since(9, parents)), pg_catalog.obj_description(c.oid, 'pg_class')
            FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            WHERE \(Self.isObject) AND \(try condition(.object(ref)))
            """
    }

    /// Number, name, type, type OID, not null, not null because of its domain, default, identity, generated, collation, comment.
    func columns(of relation: UInt32) -> String {
        let collation = """
            (SELECT pg_catalog.quote_ident(cn.nspname) || '.' || pg_catalog.quote_ident(co.collname) FROM pg_catalog.pg_collation co \
            JOIN pg_catalog.pg_namespace cn ON cn.oid = co.collnamespace WHERE co.oid = a.attcollation AND a.attcollation <> t.typcollation)
            """
        // CockroachDB adds a hidden `rowid` to tables without a primary key; `SELECT *` does not return it.
        let visible = server.family == .cockroach ? "AND NOT a.attishidden" : ""
        return """
            SELECT a.attnum, a.attname, pg_catalog.format_type(a.atttypid, a.atttypmod), a.atttypid, a.attnotnull,
              t.typtype = 'd' AND t.typnotnull, pg_catalog.pg_get_expr(d.adbin, d.adrelid),
              \(since(10, "a.attidentity")), \(since(12, "a.attgenerated")), \(since(9, collation)), pg_catalog.col_description(a.attrelid, a.attnum)
            FROM pg_catalog.pg_attribute a JOIN pg_catalog.pg_type t ON t.oid = a.atttypid
            LEFT JOIN pg_catalog.pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
            WHERE a.attrelid = \(Self.literal(relation)) AND a.attnum > 0 AND NOT a.attisdropped \(visible)
            ORDER BY a.attnum
            """
    }

    /// Type OID and label, in the order of the enum.
    func enumLabels(_ types: Set<UInt32>) -> String {
        """
        SELECT e.enumtypid, e.enumlabel FROM pg_catalog.pg_enum e WHERE e.enumtypid IN (\(Self.list(types))) \
        ORDER BY e.enumtypid, e.enumsortorder
        """
    }

    /// Name, kind, own columns, target OID, target schema, target name, target columns, on update, on delete, definition, index OID.
    func constraints(of relation: UInt32) -> String {
        // A foreign key to a partitioned table has a copy for each partition of the target, on the same table. The copies that a
        // partition has of the keys of its parent stay, because their original is on another table.
        let isOriginal = since(11, """
            AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_constraint up WHERE up.oid = con.conparentid AND up.conrelid = con.conrelid)
            """, otherwise: "")
        return """
        SELECT con.conname, con.contype, con.conkey, con.confrelid, fn.nspname, fc.relname, con.confkey, con.confupdtype, con.confdeltype,
          pg_catalog.pg_get_constraintdef(con.oid), \(server.family == .redshift ? "NULL" : "con.conindid")
        FROM pg_catalog.pg_constraint con LEFT JOIN pg_catalog.pg_class fc ON fc.oid = con.confrelid
        LEFT JOIN pg_catalog.pg_namespace fn ON fn.oid = fc.relnamespace
        WHERE con.conrelid = \(Self.literal(relation)) \(isOriginal) ORDER BY con.conname
        """
    }

    /// OID, name, unique, primary, method, predicate, key columns (0 is an expression), how many of them count, definition.
    /// An index whose creation failed does not guarantee anything, so it does not count as unique. Redshift has no indexes.
    func indexes(of relation: UInt32) -> String? {
        guard server.family != .redshift else { return nil }
        return """
            SELECT i.indexrelid, c.relname, i.indisunique AND i.indisvalid, i.indisprimary, am.amname, pg_catalog.pg_get_expr(i.indpred, i.indrelid),
              i.indkey, \(since(11, "i.indnkeyatts", otherwise: "i.indnatts")), pg_catalog.pg_get_indexdef(i.indexrelid)
            FROM pg_catalog.pg_index i JOIN pg_catalog.pg_class c ON c.oid = i.indexrelid LEFT JOIN pg_catalog.pg_am am ON am.oid = c.relam
            WHERE i.indrelid = \(Self.literal(relation)) ORDER BY c.relname
            """
    }

    /// One row with the text of each expression, for the given pairs of index and position.
    func indexExpressions(_ positions: [(index: UInt32, position: Int)]) -> String {
        "SELECT " + positions.map { "pg_catalog.pg_get_indexdef(\(Self.literal($0.index)), \($0.position), true)" }.joined(separator: ", ")
    }

    /// Relation OID, column number, column name.
    func columnNames(of relations: Set<UInt32>) -> String {
        """
        SELECT a.attrelid, a.attnum, a.attname FROM pg_catalog.pg_attribute a WHERE a.attrelid IN (\(Self.list(relations))) AND a.attnum > 0
        """
    }

    func viewDefinition(of relation: UInt32) -> String { "SELECT pg_catalog.pg_get_viewdef(\(Self.literal(relation))::oid, true)" }

    /// One row for each option, or a single one without option: server, option, value.
    func foreignTable(_ relation: UInt32) -> String {
        """
        SELECT s.srvname, o.option_name, o.option_value FROM pg_catalog.pg_foreign_table f \
        JOIN pg_catalog.pg_foreign_server s ON s.oid = f.ftserver \
        LEFT JOIN LATERAL pg_catalog.pg_options_to_table(f.ftoptions) o ON true WHERE f.ftrelid = \(Self.literal(relation))
        """
    }

    /// Column number, option, value.
    func foreignColumnOptions(of relation: UInt32) -> String {
        """
        SELECT a.attnum, o.option_name, o.option_value FROM pg_catalog.pg_attribute a \
        CROSS JOIN LATERAL pg_catalog.pg_options_to_table(a.attfdwoptions) o \
        WHERE a.attrelid = \(Self.literal(relation)) AND a.attnum > 0 AND NOT a.attisdropped ORDER BY a.attnum, o.option_name
        """
    }

    /// Quoted, because the server reads a bare number above 2147483647 as a `bigint`.
    static func literal(_ oid: UInt32) -> String { "'\(oid)'" }
    static func list(_ oids: Set<UInt32>) -> String { oids.sorted().map(literal).joined(separator: ", ") }
}
